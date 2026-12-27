//! App：窗口生命周期 + 消息循环 + 帧调度。
//!
//! M1：SDF 圆角、atlas、脏矩形局部重绘。
//! M2：GDI 字形文字层。
//! M3：状态 → 声明式 view（scene）→ layout → 图元 → diff（脏区由场景快照算出）→ 提交。
//! M4：滚动容器（裁剪 + 偏移）→ 非虚拟列表 + 滚动条；焦点链 + 键盘分发。
const std = @import("std");
const match = @import("match.zig");
const filesize = @import("filesize.zig");
const wfs = @import("win32/fs.zig");
const win32 = @import("win32/window.zig");
const clipboard = @import("win32/clipboard.zig");
const ime = @import("win32/ime.zig");
// 第十六批：原生文件对话框 + 拖放收文件
const dialog = @import("win32/dialog.zig");
const drop = @import("win32/drop.zig");
const icon = @import("win32/icon.zig");
const single = @import("win32/single.zig");
// 通知区图标（托盘）+ 系统菜单
const tray = @import("win32/tray.zig");
// 任务栏进度 / 角标（ITaskbarList3）与全局热键（RegisterHotKey）
const taskbar_mod = @import("win32/taskbar.zig");
const hotkey_mod = @import("win32/hotkey.zig");
const uia = @import("win32/uia.zig");
// 第十七批：补间动画层（纯逻辑）+ 只在有动画时跑的 16ms 计时器
const animate = @import("animate.zig");
const backend_mod = @import("d3d11_backend/backend.zig");
const Backend = backend_mod.Backend;
const Quad = backend_mod.Quad;
const DirtySet = backend_mod.DirtySet;
const decode = @import("image/decode.zig");
const imagePipe = @import("image/pipe.zig");
const atlas = @import("d3d11_backend/atlas.zig");
const text_mod = @import("dwrite_text/text.zig");
const layout = @import("layout/layout.zig");
const scene = @import("scene/scene.zig");
const rich = @import("scene/rich.zig");
const text_edit = @import("text_edit.zig");
const FrameArena = @import("core/frame_arena.zig").FrameArena;
const theme = @import("theme.zig");
const view_ids = @import("ids.zig");
const decode_mod = @import("image/decode.zig");
const net = @import("net.zig");
// 第 1 阶段：帧飞行记录器（`ZFLY_RECORD=1` 才落盘，默认零开销）
const flight = @import("debug/flight.zig");
const widgets = @import("widgets/root.zig");

/// 服务发现：`src/zfly.zig` 是门面（只做 re-export），框架自己的实现住在这里。
/// 这个仓库只有框架 + demo 面板，不含任何业务代码。
/// 按客户区宽度能放几列：以前写死 4 列，1100 宽窗口右边空 500 px。
/// 至少 2 列（窄窗也别只剩一列），最多 12 列（避免卡片小到看不清）。
fn wallCols(client_w: u32, s: f32, m: theme.Metrics) usize {
    const avail = @as(f32, @floatFromInt(client_w)) - 2 * m.wall_pad_x * s;
    const unit = (m.wall_card_w + m.wall_gap) * s;
    if (unit <= 0) return 2;
    const raw = (avail + m.wall_gap * s) / unit;
    if (raw < 2) return 2;
    const n: usize = @intFromFloat(@floor(raw));
    return @min(n, 12);
}

/// 命中测试自测开关：只在 Debug 跑一次，把"旧线性扫 / 新命中表"放同一批点上比。
/// #27 这种"看起来该很快"的优化，没有秒表就只能靠感觉——所以留着这条探针
const hit_bench = @import("builtin").optimize == .debug;

const WM_QUIT: u32 = 0x0012;
const VK_ESCAPE: usize = 0x1B;
const VK_SPACE: usize = 0x20;
const VK_TAB: usize = 0x09;
const VK_RETURN: usize = 0x0D;
const VK_UP: usize = 0x26;
const VK_DOWN: usize = 0x28;
const VK_HOME: usize = 0x24;
const VK_END: usize = 0x23;
const VK_PRIOR: usize = 0x21;
const VK_NEXT: usize = 0x22;
const VK_LEFT: usize = 0x25;
const VK_RIGHT: usize = 0x27;
const VK_BACK: usize = 0x08;
const VK_DELETE: usize = 0x2E;
const VK_SHIFT: usize = 0x10;
const VK_CONTROL: usize = 0x11;
const VK_A: usize = 0x41;
const VK_C: usize = 0x43;
const VK_V: usize = 0x56;
const VK_X: usize = 0x58;
const VK_Y: usize = 0x59;
const VK_Z: usize = 0x5A;
/// 老式编辑快捷键：Ctrl+Insert = 复制、Shift+Insert = 粘贴（和 Ctrl+C/V 等价）
const VK_INSERT: usize = 0x2D;
const VK_F5: usize = 0x74;
const VK_F9: usize = 0x78;

const row_count = 18;
const row_labels = [_][]const u8{
    "渲染目标",
    "状态机与视图",
    "布局与 Diff",
    "文字层",
    "滚动与列表",
    "焦点与键盘",
    "对象池",
    "帧统计",
    "主题与色板",
    "图标图集",
    "字形缓存",
    "DPI 适配",
    "输入分发",
    "脏区合并",
    "批提交",
    "顶点池",
    "时间线动画",
    "无障碍",
};
/// 侧栏的英文版（`ZFLY_DEMO_LANG=en` 时用）。框架不做 i18n，这只是自带示例的文案表。
const row_labels_en = [_][]const u8{
    "Render target",     "State and view", "Layout and diff", "Text layer",
    "Scroll and list",   "Focus and keys", "Object pool",     "Frame stats",
    "Theme and palette", "Icon atlas",     "Glyph cache",     "DPI scaling",
    "Input dispatch",    "Dirty merging",  "Batching",        "Vertex pool",
    "Timeline anim",     "Accessibility",
};
/// 行节点的语义 id（hover / press / focus 用 id 而不是坐标）
const sid_row_base: u32 = view_ids.row_base;

inline fn sidRow(i: usize) u32 {
    return sid_row_base + @as(u32, @intCast(i));
}

/// 顶栏菜单按钮 / 浮层里的菜单项 / 菜单底板（底板只负责吞掉落到缝里的点击）
const sid_menu_btn: u32 = view_ids.menu_btn;
const sid_menu_item_base: u32 = view_ids.menu_item_base;
const sid_menu_bg: u32 = view_ids.menu_bg;
/// 自绘标题栏的三个窗口按钮：最小化 / 最大化(还原) / 关闭
const sid_tb_btn_base: u32 = view_ids.tb_btn_base;
/// 滚动条：滑块（拖动）/ 轨道（点一下跳一页）
const sid_scroll_thumb: u32 = view_ids.scroll_thumb;
const sid_scroll_track: u32 = view_ids.scroll_track;
/// M6 单行输入框
const sid_edit: u32 = view_ids.edit;
/// demo 卡片里的主按钮：给个 id 是为了让它进焦点链（方向键能落上去）
const sid_run: u32 = view_ids.run_btn;
/// 表格验收页的号段：行 / 表头 / 分隔线 / 格内勾选框
const table_row_base: u32 = 6000;
/// 自写输入法候选条：第 i 个候选的命中 id
const sug_base: u32 = 9000;
/// 产品侧验收页号段：表头 / 表格行 / 侧栏导航
const prod_head_base: u32 = 7100;
const prod_row_base: u32 = 7200;
const prod_nav_base: u32 = 7300;
const prod_div_base: u32 = 7400;
const prod_sb_track_id: u32 = 7500;
const prod_sb_thumb_id: u32 = 7501;
/// 第三十批：表体作为一个 Tab 停靠点（整张表一个焦点，行内用 ↑↓ 走）
const prod_list_id: u32 = 7510;
/// 产品页一屏最多摆几行（34 DIP 行高，760 高的窗口放 16 行刚好）
const prod_vis_rows: usize = 16;
/// 表格页底部那根横向滚动条（轨道 / 滑块）
/// 输入框右键菜单：底板 + 四项（剪切 / 复制 / 粘贴 / 全选）
const sid_ctx_bg: u32 = view_ids.ctx_bg;
const sid_ctx_item_base: u32 = view_ids.ctx_item_base;
/// 图标预烘的三档边长（设备像素）：按实际显示尺寸选最接近的一档，避免大幅缩采样
const icon_px_sizes = [_]u32{ 28, 64, 112 };
const iconKinds = [_]atlas.IconKind{ .disc, .stripes, .ring, .check };

const menu_items = [_][]const u8{ "切换强调色", "回到顶部" };

/// 输入框右键菜单：文案与右端快捷键提示一一对应（顺序即 sid 顺序）
const ctx_items = [_][]const u8{ "剪切", "复制", "粘贴", "全选" };
const ctx_keys = [_][]const u8{ "Ctrl+X", "Ctrl+C", "Ctrl+V", "Ctrl+A" };

/// 光标闪烁周期（ms）：接近系统默认的 530，老机上一次 WM_TIMER 就是一帧
const caret_blink_ms: u32 = 530;

/// 托盘回调消息的区间：`WM_APP + 100 + (id & 0x7F)`。
/// 128 个图标够用，区间留在 wndproc 里一次比较就能分流。
const tray_msg_lo: u32 = tray.callbackMessage(0);
const tray_msg_hi: u32 = tray_msg_lo + 0x80;

/// 外部视图能同时绑几个编辑内核。**16 不是目标，是上限**：产品侧实测一屏就能用满 4 个
/// （地址栏 / 过滤词 / 搜索框 / 改名框），第 5 个静默失败最难查。每槽 `Editor` 现在约 6 KB
/// （4 KB 文本 + 约 2 KB 撤销历史），16 槽 ≈ 96 KB/窗口，换来"再塞十个输入框也不会哑"。
/// 真到用满 16 个，说明该换成动态表了，不该再往上加数字。
const ext_edit_slots: usize = 16;

/// F9 演练用的合成序列与节奏（让逐字出现看得清，又不至于像卡住）
const ime_probe_seq = [_][]const u8{ "n", "ni", "nih", "niha", "nihao" };
const ime_probe_step_ms: u32 = 200;
/// 演练计时器的 id：跟光标闪烁的 0 分开，方便 WM_TIMER 里分流
const ime_probe_timer_id: usize = 2;

/// cfg 自动热重载：轮询 zfly.ini 的指纹（mtime + 字节数），变了就重读一次。
/// 周期取 400ms：人眼看不出延迟，一次 stat 十几微秒，静置时 CPU 仍是 0.000s。
/// 代价是 `WaitMessage` 每 400ms 醒一次（不出帧，只是醒来对比一个时间戳）。
const cfg_watch_timer_id: usize = 3;
const cfg_watch_ms: u32 = 400;

/// 外部定时器的 id 从这里往上发，避开 0（光标闪烁）/ 2（demo 演练）/ 3（cfg 轮询）
const hook_timer_base: usize = 100;
/// 号码定义在 `win32/window.zig` 的 `WM_WAKE`：`net_worker` 要往同一个 hwnd 投同一条消息，
/// 两处各写一份迟早会漂，所以只留一个真源。
const WM_APP_WAKE: u32 = win32.WM_WAKE;

/// 第十七批：动画计时器。只在有补间在跑的时候开，跑完就 KillTimer——
/// 静止时仍然零唤醒（这点和 cfg 轮询的 400ms 不一样，那个是一直开着）。
/// 模态期节拍器：原生对话框（`IFileDialog` / comdlg32）自带模态消息循环，
/// 把外层 `while (PeekMessage)` 卡住，但那条循环照样把 `WM_TIMER` 派发到本窗口。
/// 于是对话框开着时开一个 16ms 计时器，让"要出帧"的状态（视频、补间、图片回调）
/// 继续往前走。id 取 5，避开 0/2/3/4 和 100 起的外部区间。
const modal_tick_id: usize = 5;
const modal_tick_ms: u32 = 16;

/// 单调毫秒钟（kernel32）。用 GetTickCount64 而不是 std.time：前者跨休眠也算、
/// 不需要每帧重开 Timer，而且 64 位不会在 49 天后回绕。
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
extern "kernel32" fn QueryPerformanceCounter(c: *i64) callconv(.winapi) i32;
extern "kernel32" fn QueryPerformanceFrequency(f: *i64) callconv(.winapi) i32;

/// 高精度墙钟纳秒（QPC）。分段计时用：GetTickCount64 只有 ~15.6ms 一跳，
/// 量"上传一张图 3ms"完全量不出来。
fn qpcNs() u64 {
    var f: i64 = 0;
    _ = QueryPerformanceFrequency(&f);
    if (f == 0) return 0;
    var c: i64 = 0;
    if (QueryPerformanceCounter(&c) == 0) return 0;
    return @intCast(@divTrunc(@as(i128, c) * 1_000_000_000, f));
}

fn nsToMs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

// ---- 启动计时（第三十三批）----
// "双击到出画面"是用户唯一能直接感觉到的一个数，必须由程序自己报，不能靠外面掐表猜。
// 口径：进程创建时刻 → 第 1 帧 present 完成，用 Win32 的 FILETIME 相减，单位 100ns。
const FILETIME = extern struct {
    dw_low: u32,
    dw_high: u32,
};

// 返回类型按 Win32 的 BOOL 手写 i32，绕开 std 的 Bool(c_int) 包装（这层包装在 0.17 里
// 不能直接和整数比较，为一行判定去套一层不划算）。
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcessTimes(
    h_process: ?*anyopaque,
    creation: *FILETIME,
    exit_time: *FILETIME,
    kernel_time: *FILETIME,
    user_time: *FILETIME,
) callconv(.winapi) i32;
extern "kernel32" fn GetSystemTimeAsFileTime(t: *FILETIME) callconv(.winapi) void;

fn fileTimeToU64(t: FILETIME) u64 {
    return (@as(u64, t.dw_high) << 32) | @as(u64, t.dw_low);
}

/// 三个锚点（都是"进程创建→此刻"的 ms），用来把启动拆成三段：
///   boot_main_ms    ：进 main 了（PE 加载 + CRT 起来）
///   boot_created_ms ：App.create 返回（窗口 + D3D11 设备 + 字体/图集都备好）
///   boot_run_ms     ：进消息循环（App 字段，见 run）
pub var boot_main_ms: u64 = 0;
pub var boot_created_ms: u64 = 0;

/// main 的第一件事就调它，别在它前面做任何 IO/分配，否则这行数的就不是"加载"。
pub fn noteMainEntry() void {
    boot_main_ms = bootElapsedMs();
}

/// 本进程从**创建**到现在过了多少毫秒。拿不到就返回 0（不阻塞任何逻辑）。
pub fn bootElapsedMs() u64 {
    var creation: FILETIME = undefined;
    var exit_t: FILETIME = undefined;
    var kernel_t: FILETIME = undefined;
    var user_t: FILETIME = undefined;
    if (GetProcessTimes(GetCurrentProcess(), &creation, &exit_t, &kernel_t, &user_t) == 0) return 0;
    var now: FILETIME = undefined;
    GetSystemTimeAsFileTime(&now);
    const diff = fileTimeToU64(now) -% fileTimeToU64(creation);
    return diff / 10_000;
}

/// 外部定时器 id 分配。纯逻辑、不碰窗口，可以直接单测。
/// 用尽（≥0xffff）返回 null，调用方据此报「开不出来」。
fn hookIdAlloc(next: *usize) ?usize {
    const id = next.*;
    if (id >= 0xffff) return null;
    next.* += 1;
    return id;
}

test "hookIdAlloc 从 100 起单调增，用尽返回 null" {
    var n: usize = hook_timer_base;
    try std.testing.expectEqual(@as(usize, 100), hookIdAlloc(&n).?);
    try std.testing.expectEqual(@as(usize, 101), hookIdAlloc(&n).?);
    n = 0xfffe;
    try std.testing.expectEqual(@as(usize, 0xfffe), hookIdAlloc(&n).?);
    n = 0xfffe + 1;
    try std.testing.expect(hookIdAlloc(&n) == null);
    // 用尽之后再调还是 null（不越界、不绕回）
    try std.testing.expect(hookIdAlloc(&n) == null);
    _ = &n;
}

/// diff 的跨帧身份号段（节点 .keyed(k) 用）：
/// 1–99 = 输入框 / 组合串，200–299 = 菜单与浮层，1000+ = 列表行。
/// 只给"这帧可能有、下帧可能没有"的节点打，静态节点一律留 null。
const key_ime_comp: u32 = 1;

/// 输入框内部同样全是"可能消失"的节点（文本分段、光标、占位、选区底），
/// 而且它们的**数量和位置都随文本变** —— 必须逐个打 key，否则上屏那一下
/// 仍会把后面的大容器顶歪（实测上屏帧 638,838 px，调试打印看到
/// `text(388,502,233x16)` 跟 `box(376,542,684x799)` 配对）。
const key_edit_placeholder: u32 = 10;
const key_edit_caret: u32 = 13;
/// 文本段：20 + 段起始字节偏移（同段跨帧偏移不变，内容变了也只脏该段）
const key_edit_seg_base: u32 = 20;
/// 选区底色块：40 + 段起始字节偏移
const key_edit_sel_base: u32 = 40;
/// 选区块里的文字：60 + 段起始字节偏移（keyed 子树里每个节点都要打 key）
const key_edit_sel_text_base: u32 = 60;
/// 多行：每条视觉行容器一个 key（5000 + 行序号）。行数随内容变，
/// 不打 key 的话插/删一行会把后续所有行的子节点整体顶歪（同 638,838 px 那个坑）。
/// 基数取 5000，避开「60 + 字节偏移」的段 key（4096 缓冲最大约 4156）。
const key_edit_line_base: u32 = 5000;
/// 多行输入框最多同时显示几行（超出就只画光标所在的那一窗，见 buildEditMultiline）
const edit_max_rows: usize = 4;
/// 多行编辑器要量字：`Editor` 不认识字体，把「Text 实例 + 字号 + 字重」
/// 打包成一个 ctx 传进去，回调里再还原。签名必须和 `Editor.MeasureFn` 对齐。
const MeasureCtx = struct { t: *text_mod.Text, size: f32, weight: u16 };

fn measureThunk(ctx: ?*anyopaque, bytes: []const u8) f32 {
    const c: *MeasureCtx = @ptrCast(@alignCast(ctx.?));
    return c.t.measure(bytes, c.size, c.weight);
}

/// 把颜色整体提亮 amt（0~1）：浮层靠"比底色亮一档"表达层级，
/// 这版没有真正的描边/阴影，用两层圆角叠放代替
/// 简易子串包含：ASCII 忽略大小写（中文按字节原样比）。产品页"输入即筛"用。
/// 实现搬去了 `match.zig`（那边能进纯逻辑测试）。
fn matchIgnoreCase(hay: []const u8, needle: []const u8) bool {
    return match.ignoreCase(hay, needle);
}

fn elevate(c: [4]f32, amt: f32) [4]f32 {
    return .{
        @min(1, c[0] + amt),
        @min(1, c[1] + amt),
        @min(1, c[2] + amt),
        c[3],
    };
}

/// 建浮层时要用的锚点：视图只记节点指针，等 solveRoot 跑完再读 rect。
/// 原来住在产品仓的 `views/ctx.zig`，产品搬走后这份留在框架（demo 与浮层求解都要它）。
///
/// 整树接管的消费方建完树要**回填**它（走 `ViewApi.mark*` 那几个口子）：
/// 滚动条几何、hover 行、菜单按钮、输入框本体都不是"节点自己会说话"的东西，
/// 框架只能靠消费方指认。不回填不算错，只是对应的框架交互（拖滑块、点输入框
/// 落光标、弹菜单）不会有反应。
pub const ViewRefs = struct {
    /// 顶栏菜单按钮
    menu_btn: ?*scene.Node = null,
    /// 当前 hover 的行节点
    hover_row: ?*scene.Node = null,
    /// 滚动容器本体（hover 行的屏幕 y 要减掉它的 scroll_y）
    list: ?*scene.Node = null,
    /// 滚动条轨道 / 滑块：solve 之后再读 rect 存进 App，给拖拽算比例
    rail: ?*scene.Node = null,
    thumb: ?*scene.Node = null,
    /// 视口高与可滚距离（拖拽时要知道「滑块能走多远」和「内容能滚多远」）
    view_h: f32 = 0,
    max_scroll: f32 = 0,
    /// 输入框本体（solve 后读 rect：文本起点 + 内容宽，点击定位与横向滚动都用它）
    edit_box: ?*scene.Node = null,
};

/// 命中表条目：只留命中测试要用的三样东西（矩形、裁剪、id），
/// 比整条快照（UV / 颜色 / 文字哈希…）小得多，遍历时缓存友好（#27）
const HitEntry = struct {
    rect: layout.Rect,
    clip: ?[4]f32,
    id: u32,
};

/// demo 面板的界面状态 —— 它不是框架状态。
///
/// 框架只提供窗口外壳、布局、控件、绘制和输入；面板自己在这里记产品列表、
/// 表格验收页、动画示范这些**产品侧**数据。放进独立子结构是为了让边界可见：
/// 出现 `self.ui.` 的地方，就是面板与框架还没分干净的位置。
pub const Ui = struct {
    /// `ZFLY_DEMO_DEVICE_REBUILD=<帧号>`：到那一帧伪造一次设备丢失（验收用，0 = 关）
    rebuild_at_frame: u32 = 0,
    /// 框架自带示例的文案语言（`ZFLY_DEMO_LANG=en|zh` 覆盖，默认跟系统界面语言）。
    /// **框架本身不绑定语言**：产品传什么字符串就画什么，这只是自带示例的文案表。
    ui_lang_en: bool = true,
    /// 产品侧验收页（`ZFLY_DEMO_PRODUCT=1`）：侧栏 + 搜索 + 表格 + 状态栏
    product_page: bool = false,
    prod_tab: usize = 0,
    prod_sort: ?widgets.table.Sort = null,
    /// 选中的**视觉行号**（画高亮、判键盘落点都用它）；9999 = 没选中
    prod_sel: usize = 9999,
    /// 选中的**数据下标**（排序/筛选后行号会变，靠它把"同一个文件"追回来）；
    /// 9999 = 没选中。筛选把选中项滤掉时这里保留，清掉搜索词它就会回来。
    prod_sel_data: usize = 9999,
    /// 产品页列宽（可拖）
    prod_w: [3]f32 = .{ 320, 100, 170 },
    /// 产品页的目录数据源（读一次，512 条上限）：默认当前目录，`ZFLY_PROD_DIR` 可覆盖
    prod_dir_path: []const u8 = ".",
    prod_dir_buf: [300]u8 = undefined,
    prod_loaded: bool = false,
    prod_total: usize = 0,
    prod_names: [512][96]u8 = undefined,
    prod_lens: [512]u16 = undefined,
    prod_sizes: [512]u64 = undefined,
    prod_secs: [512]i64 = undefined,
    prod_isdir: [512]bool = undefined,
    /// 排序/筛选后的"第 k 行 → 数据下标"
    prod_order: [512]u16 = undefined,
    prod_n: usize = 0,
    prod_off: usize = 0,
    prod_shown: usize = 0,
    /// 表格体内的滚动量，**设备像素**（VList 的几何单位；行号由它除行高算出来）
    prod_vscroll: f32 = 0,
    prod_open: ?usize = null,
    prod_open_label: [96]u8 = undefined,
    prod_open_len: usize = 0,
    /// 产品页右侧滚动条：拖拽状态 + solve 后的几何
    prod_sb_drag: bool = false,
    prod_sb_grab: f32 = 0,
    prod_sb_pending: ?*scene.Node = null,
    prod_sb_track_rect: [4]f32 = .{ 0, 0, 0, 0 },
    prod_sb_view: f32 = 0,
    prod_sb_content: f32 = 0,
    /// 产品页表头分隔线拖拽：列号 + 抓取偏移 + 表格矩形（solve 后才有值）
    prod_div_drag: ?usize = null,
    prod_div_off: f32 = 0,
    prod_rect: [4]f32 = .{ 0, 0, 0, 0 },
    prod_pending: ?*scene.Node = null,
    /// F9 演练：0 = 没在跑；1..5 = 当前显示到第几个字；6 = 该上屏了
    ime_probe_step: u8 = 0,
    /// `ZFLY_DEMO_PARTIAL_SCROLL=1`：滚轮滚动不再强制整屏重绘，走 partial。
    /// 用来复现"滚过去之后脏区盖不全 → 旧像素残留"（#9 的外部上报），默认关。
    scroll_partial: bool = false,
    /// 验收钩子：`ZFLY_DEMO_THUMB=1` 时给任务栏缩略图挂两个按钮，点击打到 stderr
    thumb_buttons: bool = false,

    /// 读验收开关（`ZFLY_DEMO_*`）。面板的开关归面板自己读，框架侧不再碰这些名字；
    /// 唯一留在 createWith 的是"文字对比实例"——那要引擎资源，不是界面状态。
    pub fn init() Ui {
        var ui: Ui = .{};
        // 自带示例的界面语言：默认跟系统界面语言走（中文 Windows 出中文，其余出英文），
        // `ZFLY_DEMO_LANG=en|zh` 覆盖它。只影响 demo 的文案，框架本身不绑定语言。
        {
            ui.ui_lang_en = !win32.uiLanguageIsChinese();
            var lbuf: [16]u16 = undefined;
            const n = win32.GetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_DEMO_LANG"), &lbuf, lbuf.len);
            if (n > 0 and n < lbuf.len) {
                var utf8: [16]u8 = undefined;
                if (std.unicode.utf16LeToUtf8(&utf8, lbuf[0..n])) |len| {
                    const v = utf8[0..len];
                    if (std.ascii.eqlIgnoreCase(v, "en") or std.mem.startsWith(u8, v, "en-")) {
                        ui.ui_lang_en = true;
                    } else if (std.ascii.eqlIgnoreCase(v, "zh") or std.mem.startsWith(u8, v, "zh-")) {
                        ui.ui_lang_en = false;
                    }
                } else |_| {}
            }
        }
        // 设备丢失恢复的验收开关（`ZFLY_DEMO_DEVICE_REBUILD=<帧号>`）：
        // 真丢设备没法按需触发（要真 TDR / 真拔显卡），所以这里在指定帧上
        // **伪造一次"设备已丢失"标志**，让生产代码里那条恢复路径原样跑一遍。
        // 日志会明确写"模拟"，不会和真丢设备混在一起。
        {
            var rbuf: [16]u16 = undefined;
            const n = win32.GetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_DEMO_DEVICE_REBUILD"), &rbuf, rbuf.len);
            if (n > 0 and n < rbuf.len) {
                var utf8: [32]u8 = undefined;
                if (std.unicode.utf16LeToUtf8(&utf8, rbuf[0..n])) |len| {
                    if (std.fmt.parseInt(u32, utf8[0..len], 10)) |v| {
                        if (v > 0) ui.rebuild_at_frame = v;
                    } else |_| {}
                } else |_| {}
            }
        }
        // 产品侧验收页（`ZFLY_DEMO_PRODUCT=1`）
        {
            var pbuf: [16]u16 = undefined;
            if (win32.GetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_DEMO_PRODUCT"), &pbuf, pbuf.len) > 0 and pbuf[0] == '1') {
                ui.product_page = true;
            }
        }
        // 控件集 / 滚动 / 缩略图验收钩子：各弹一屏看控件长什么样。默认全关，正常界面不受影响。
        {
            var tb2: [16]u16 = undefined;
            if (win32.GetEnvironmentVariableW(@ptrCast(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_DEMO_PARTIAL_SCROLL")), &tb2, tb2.len) > 0 and tb2[0] == '1') {
                ui.scroll_partial = true;
                std.debug.print("[demo] 滚动走 partial（复现脏区盖不全，别用来验收画面）\n", .{});
            }
            // 任务栏缩略图按钮（第一批外围功能里的第三条）。真正挂上去要等窗口显示之后，
            // 见消息循环里 `frames == 1` 那处。
            var tb5: [16]u16 = undefined;
            if (win32.GetEnvironmentVariableW(@ptrCast(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_DEMO_THUMB")), &tb5, tb5.len) > 0 and tb5[0] == '1') {
                ui.thumb_buttons = true;
                std.debug.print("[demo] 缩略图按钮验收钩子已排队（窗口显示后挂）\n", .{});
            }
        }
        return ui;
    }
};

/// 帧统计与诊断：只服务于"观察自身运行"，不参与画面内容。
/// 这一坨可以在运行时全清零、全关掉，界面一个像素都不变 —— 所以它不该和界面状态混在一起。
pub const Stat = struct {
    /// `ZFLY_DIRTY=1`：每帧把脏区账本打出来（块数 / 面积 / 每块矩形）。
    /// 用来判"该脏的那块脏了没有"，而不是靠肉眼比截图。
    dirty_probe: bool = false,
    /// 上一帧因为文字烘焙预算没画全的行矩形：这一帧并进脏区重画一遍。
    /// 快照比的是文字哈希，"这一帧少画了几个字、下一帧补上了"它看不见——
    /// 不单独记账，补出来的字就永远留在 canvas 外面（冷内容第一次进视口时最明显）。
    text_dirty_prev: [32][4]f32 = undefined,
    text_dirty_prev_n: usize = 0,
    full_frames: u64 = 0,
    partial_frames: u64 = 0,
    /// 上一帧的统计（给界面上的「帧统计」面板用；drawFrame 里更新）
    last_changed: u32 = 0,
    last_quads: usize = 0,
    hud_frames: u64 = 0,
    hud_full: u64 = 0,
    hud_partial: u64 = 0,
    hud_changed: u32 = 0,
    hud_quads: usize = 0,
    hud_stale: bool = true,
    /// 上一次面板刷新时的已烘相位数：用来判「这一段还在烤字吗」。
    /// 面板只在外部消息时刷新（否则自激重绘），但烤字期间屏幕其实一直在变，
    /// 冻结的面板会让人误判成「帧停了」（issue #13 的现场就是 panel 停在第 3 帧
    /// 而真实帧数早跑到 15 往上）
    hud_phases_prev: u32 = 0,
    /// 启动自检①（present 计数 == 帧数）是否已经报过成功
    present_ok_reported: bool = false,
    /// 本帧分段耗时（纳秒）：构建（建节点+两趟布局）、装配（flatten+快照）、diff、渲染
    prof_build_ns: u64 = 0,
    /// build 里再分两段：view（场景构建 + 文本度量）与 solve（两趟布局）
    prof_view_ns: u64 = 0,
    prof_solve_ns: u64 = 0,
    prof_quads_ns: u64 = 0,
    prof_diff_ns: u64 = 0,
    prof_render_ns: u64 = 0,
    bench_on: bool = false,
    /// `ZFLY_DIRTY_CHECK=1`：A/B 自检（部分重绘一帧 vs 紧接着的整屏重绘），
    /// 差值落在脏区外的就是"部分重绘漏掉的像素"。诊断残影用，默认关。
    /// `=2` 换成整屏 vs 整屏：两帧同样的画面互比，量出平台噪声底（取整/色彩空间），
    /// 用来把上一种模式下动辄上万的差异分成"真漏"和"噪声"。
    dirty_check: u8 = 0,
    dirty_check_n: u32 = 0,
    /// A/B 比对的节奏：默认 4 帧一比；`ZFLY_DIRTY_CHECK_EVERY` 可改，=1 逐帧比
    dirty_check_every: u32 = 4,
    bench_n: u32 = 0,
    bench_sum: [8]u64 = @splat(0),
    bench_max: [8]u64 = @splat(0),
    bench_last_ts: u64 = 0,
    bench_win_ts: u64 = 0,
    /// quad 上限截断只报一次（否则每帧刷屏）
    quad_capped: bool = false,
};

pub const App = struct {
    /// demo 面板的界面状态。框架侧只在这里借道，别在框架主干里直接改面板数据。
    ui: Ui = .{},
    /// 帧统计与诊断（分段计时 / bench 汇总 / HUD 快照 / 脏区自检）。
    stat: Stat = .{},
    /// 卡死自证（`ZFLY_WATCHDOG=1`）：drawFrame 的关键点往 `zfly_watchdog.log` 追加时间戳，
    /// 进程卡住时最后一行就是断点。null = 没开，不进热路径；destroy 里关。
    wd: ?std.Io.File = null,
    win: win32.Window,
    /// 当前窗口图标（两档句柄）。create 里先挂系统默认，`setWindowIconPath` 可覆盖；
    /// destroy 里释放。
    hicon: icon.Set = .{},
    /// 单实例互斥体句柄（`claimSingleInstance` 之后持有）。进程活着期间不能放。
    inst_mutex: ?*anyopaque = null,
    /// 托盘：挂上之后 `tray_data` 有值，`destroy` 里摘掉。
    tray_data: ?tray.Data = null,
    /// 托盘右键菜单项（`addTray` 时拷进来的，label 也拷，字面量可以传但别指望它长期有效）
    tray_items: []tray.Item = &.{},
    /// 托盘自己加载的图标（`icon_path` 给的）。和窗口图标分开持有，各自释放。
    tray_icon: icon.Set = .{},
    /// 任务栏接口（`ITaskbarList3`）：第一次用才创建，null / 未 ok = 这条系统没有
    taskbar: taskbar_mod.Taskbar = .{},
    /// 已登记的全局热键 id（destroy 时统一注销，否则组合一直被占着）
    hotkeys: [8]u32 = std.mem.zeroes([8]u32),
    hotkey_n: usize = 0,
    /// 任务栏角标图标（由 `setTaskbarOverlay` 加载并持有）
    taskbar_overlay: icon.Set = .{},
    backend: ?Backend = null,
    /// 设备重建也失败了：只能停画（窗口还在，但内容不再更新），需重启程序
    gpu_dead: bool = false,
    /// 验收钩子：ZFLY_TEST_IMAGE=1 时加载的示例纹理（默认 null，零开销）
    test_tex: ?backend_mod.TexId = null,
    /// 创建时留下的 io：事件回调里要发起请求（阻塞式，和启动加载同一口径）
    io: ?std.Io = null,
    /// 第 1 阶段：帧飞行记录器。默认关（`ZFLY_RECORD=1` 才开），关着时是个空结构
    rec: flight.Recorder = .{},
    arena: FrameArena,
    backing: std.mem.Allocator,
    /// 主题 / 尺寸 / 滚动条：全部可改（代码里改，或 zfly.ini 覆盖）
    cfg: theme.Config = .{},
    scale: f32 = 1.0,
    size: [2]u32 = .{ 0, 0 },
    /// 最大化状态（WM_SIZE 维护）：命中测试用它判断还要不要留拉伸边
    maximized: bool = false,
    /// 系统可拉伸边框的厚度（设备像素）：DPI 变了要重算
    frame_px: i32 = 0,
    mouse: [2]f32 = .{ -1, -1 },
    /// 是否已向系统注册了「鼠标离开本窗口」通知（只需注册一次）
    tracking_leave: bool = false,
    /// 交互状态：语义 id，而不是行号/坐标
    hover: ?u32 = null,
    pressed: ?u32 = null,
    /// 上一次左键按下是不是**落在本窗口**（有没有配对 DOWN）。
    /// 系统的鼠标消息按"按下时的窗口"归属：DOWN 被别的窗口/桌面拿走时，本窗口只会
    /// 收到一条孤立的 UP。那种 UP 不是点击，不许派发 click——否则抢前台、拖动、
    /// 最小化恢复这类"位置变了"的场景都会凭空点一下。
    lbtn_down: bool = false,
    /// 键盘焦点（与 hover 独立的另一条状态线）
    focus: ?u32 = null,
    /// 焦点环要不要画（MyGo 的 `rt.focusVisible`）：键盘导航置 true、
    /// 鼠标按下置 false。全窗口一个标志，不是每个控件各自记。
    focus_visible: bool = false,
    /// 本帧的 Tab 停靠点（建树顺序）。焦点链用它算"下一个/上一个"，
    /// 结构变化最多滞后一帧，而焦点移动本身就会请求重绘，所以不会错位。
    tab_stops: [128]u32 = undefined,
    tab_n: usize = 0,
    /// 停靠点当帧的矩形（[x, y, w, h]，绝对客户区像素）：方向键的空间导航用它。
    /// 只在 solve 之后有值，所以跟着 `tab_stops` 一起在每帧末收集。
    tab_rects: [128][4]f32 = undefined,
    /// 第二十批（无障碍）：每个停靠点报给屏幕阅读器的名字和语义角色。
    /// 名字是**拷贝**不是切片——节点文字活在这帧的 arena 里，下一帧就没了，
    /// 而 WM_GETOBJECT 随时可能来（读屏是异步问的）。定长 96 字节，够放短标签。
    tab_names: [128][96]u8 = undefined,
    tab_name_len: [128]u16 = undefined,
    tab_roles: [128]u32 = undefined,
    /// 第二十二批：控件自己带的状态位（勾上/半选/选中）——accState 在 focusable 之外补这些
    tab_states: [128]u32 = undefined,
    /// 输入框这类"有值"的停靠点：值也拷一份（同 tab_names 的理由，读屏是异步问的）
    tab_values: [128][128]u8 = undefined,
    tab_value_len: [128]u16 = undefined,
    /// root IAccessible 对象（每窗口一个，第一次被问就建，destroy 时放）
    acc_root: ?*uia.Obj = null,
    accent_swap: bool = false,
    /// 顶栏菜单浮层是否展开
    menu_open: bool = false,
    /// 输入框右键菜单是否展开（和顶栏菜单同时最多只有一个开着）
    ctx_open: bool = false,
    /// 右键菜单的锚点：客户区设备像素，就是按下右键的那个点
    ctx_pos: [2]f32 = .{ 0, 0 },
    /// 四项的可用性，**在打开菜单那一刻判定一次**：
    /// 绘制时不再碰剪贴板（否则每次菜单重绘都要 OpenClipboard 一回）
    ctx_en: [ctx_items.len]bool = .{ false, false, false, true },
    /// 这一次"按下"是用来关菜单的：抬起时要吞掉，不能顺手把下面的行点了一遍
    swallow_up: bool = false,
    /// 滚动偏移（像素）：内容上移为正
    scroll: f32 = 0,
    /// 焦点刚变化：只在这一帧把焦点行滚进可见区
    focus_reveal: bool = false,
    /// 状态变了要出一帧；脏区由 scene diff 算
    needs_frame: bool = true,
    force_full: bool = true,
    /// 外部自报的脏矩形（`ViewApi.markDirtyRect`）：攒着，下一帧算脏区时并进去，然后清空。
    /// 产品侧自己知道"我把哪条带换了内容"，比框架从节点反推准确，也比整屏便宜得多。
    ext_dirty: [8][4]f32 = undefined,
    ext_dirty_n: usize = 0,
    /// 跨帧场景快照（持久分配器，不随帧 arena 释放）
    prev_snaps: std.ArrayListUnmanaged(scene.Scene.Snap) = .empty,
    next_snaps: std.ArrayListUnmanaged(scene.Scene.Snap) = .empty,
    /// 命中表：每帧从快照里只挑出**可交互**的图元（带 hit_id）。
    /// 快照是几千条（列表一长更多），而可点的通常二十来条；鼠标每动一次都要查，
    /// 所以单独摊一张紧凑表，倒着走就是"看到的就是点得到的"（#27）
    hit_list: std.ArrayListUnmanaged(HitEntry) = .empty,
    /// 上一次打印的命中表规模：只在规模变了才打日志，免得刷屏
    hit_logged: usize = std.math.maxInt(usize),
    /// 命中表的几何指纹（矩形 + id 折出来的），变了才重打 dump
    hit_sig: u64 = 0,
    /// `ZFLY_HITDUMP=1`：命中表规模变化时逐条打 id + 客户区矩形（排查点不到/点错用）
    /// `ZFLY_HITDUMP`：0 关 / 1 条数变了才打 / 2 每帧都打（带帧号 + 中心点回读校验）
    hit_dump: u8 = 0,
    /// 命中测试自测是否已经跑过（Debug 版只在启动后跑一次）
    hit_bench_done: bool = false,
    /// 图标：每个 kind 预烘三档尺寸，按显示像素选最接近的一档
    icons: [4][icon_px_sizes.len]atlas.Region = undefined,
    /// 图标实际预烘档位：图集很小时会被压下来（见 init），默认就是 icon_px_sizes
    icon_sizes: [icon_px_sizes.len]u32 = icon_px_sizes,
    /// 预烘的软影贴图（浮层 / 卡片背后拉一个 quad，顶点色染黑）
    shadow: atlas.Region = .{ .u0 = 0, .v0 = 0, .u1 = 0, .v1 = 0, .w = 0, .h = 0 },
    /// 图标与字形共用的图集（CPU 侧影子副本，字形插入后按块上传）
    sheet: ?*atlas.Sheet = null,
    text: ?text_mod.Text = null,
    /// 四条文字渲染管线的对比实例（0 = P1 前恒等表 / 1 = gamma 2.0 /
    /// 2 = gamma + 4x 膨胀 / 3 = 未 hinting 轮廓自绘）。按需建，见 `textVariant`。
    tv: [4]?text_mod.Text = .{ null, null, null, null },
    /// 模态期节拍器是否开着（原生对话框正开着的时候为 true）
    modal_tick_on: bool = false,
    /// 本次模态期里画出去的帧数（关对话框时打进日志，自证"帧没停"）
    modal_frames: u32 = 0,
    /// 模态期开始时的 GetTickCount64（算帧率用；0 = 没在模态期）
    modal_t0: u64 = 0,
    /// 验收探针（`ZFLY_MODAL_PROBE=1`）：对话框开着时每拍强置一帧
    modal_probe: bool = false,
    frames: u64 = 0,
    /// 上一帧的已烘相位数（算"本帧新烘了几个"，见 `[frame] … text_baked=`）
    rec_phases_prev: u32 = 0,
    /// 面板显示用的快照值：**只在有外部消息（输入/尺寸变化）时刷新**，
    /// 否则面板数字每帧都变 → 每帧都有脏区 → 静止时也一直重绘（自激循环）
    hud: backend_mod.Stats = .{},
    /// 进入 run() 时"进程已活了多少 ms"（启动计时用；0 表示取不到）
    boot_run_ms: u64 = 0,
    /// M6：单行文本编辑（内核在 text_edit.zig，这里只做界面接线）
    editor: text_edit.Editor = .{},
    edit_focus: bool = false,
    /// 外部视图的编辑内核（惰性创建，上限 `ext_edit_slots`）。
    /// 框架只负责把字符/IME/剪贴板路由过去，光标与选区由消费方自己画。
    ext_editors: [ext_edit_slots]text_edit.Editor = @splat(text_edit.Editor{}),
    /// 槽位满了以后已经就哪个 id 报过警（同一个 id 只报一次，见 `extBind`）
    ext_full_logged: u32 = 0,
    /// 槽位对应的 hit_id：0 = 空槽（0 不是合法 hit_id，见 `ids.zig`）
    ext_ids: [ext_edit_slots]u32 = @splat(0),
    /// 当前输入路由目标：null = 框架内建输入框（`editor`）
    edit_target: ?u32 = null,
    /// 外部编辑目标的 IME 锚点（客户区设备像素，消费方经 `editCaret` 报进来）。
    /// 框架不知道外部输入框的布局，所以候选窗位置只能由它给。
    ext_caret: [2]f32 = .{ 0, 0 },
    /// 光标闪烁：亮/暗半拍。定时器**只在编辑态开着**，静止时窗口里没有计时器
    caret_on: bool = true,
    /// SetTimer 返回的 id（0 = 没开），关的时候要原样交回去
    caret_timer_id: usize = 0,
    /// cfg 自动热重载的定时器 id（0 = 没开，ZFLY_CFG_WATCH=0 时就不开）
    cfg_timer_id: usize = 0,
    /// 上次看到的 zfly.ini 指纹：[mtime 纳秒, 字节数]。文件不存在时 = {0, -1}
    cfg_stamp: [2]i128 = .{ 0, -1 },
    /// 输入框内文本起点 x（solve 之后从节点 rect 取），点击时用它把 x 换算成光标
    edit_text_x: f32 = 0,
    /// 输入框内容区宽（上一帧布局结果）：水平滚动靠它算"还能放下多少"
    edit_avail: f32 = 0,
    /// 本帧因横向滚动而跳过的前缀宽度：点击换算时要把这段加回去
    edit_skip_w: f32 = 0,
    /// 输入框的纵向几何（solve 之后刷新）：给 IME 报组合串/候选窗位置用
    edit_y: f32 = 0,
    edit_h: f32 = 0,
    /// 多行：本帧可见窗口的第一条视觉行序号与行高（点击换算 / IME 定位用）
    edit_start_row: usize = 0,
    edit_lh: f32 = 0,
    /// 尾巴：上下键按视觉行走时要用量字上下文与可用宽，键处理里没有 `m`/`s`，
    /// 所以每帧在 `buildEditMultiline` 里刷到字段上（值复制，`t` 是指向 Text 的长命指针）
    edit_mctx: MeasureCtx = undefined,
    edit_mx_w: f32 = 0,
    /// IME 组合态（状态机在 ime.zig，纯逻辑、可单测）
    ime_state: ime.State = .{},
    /// 正在拼的串（UTF-8）：只在界面上画，**不进 Editor**，定稿才 insert
    ime_comp: [ime.max_comp]u8 = undefined,
    ime_comp_len: usize = 0,
    /// 第二十三批：自写输入法模式（`ZFLY_OWN_IME=1`）。解除系统 IME 关联后，
    /// 字母进 `pin`（拼音），候选由小字典出、由候选条控件自绘，数字/空格选定上屏。
    own_ime: bool = false,
    /// 解除关联前系统给的 HIMC，窗口销毁时还回去
    own_himc: ime.HIMC = null,
    pin: [16]u8 = undefined,
    pin_len: usize = 0,
    sug_items: [8][]const u8 = undefined,
    sug_n: usize = 0,
    sug_sel: usize = 0,
    /// 产品注入的输入法引擎（null = 用演示字典）
    own_engine: ?OwnImeEngine = null,
    // ---- 分段计时汇总（ZFLY_BENCH=1 才用；每 120 帧一行 avg/max 后清零）----
    // 索引：0 view / 1 solve / 2 quads / 3 diff / 4 draw / 5 blit / 6 present / 7 帧间隔
    // 不逐帧打印：console 下每次 WriteFile 几十微秒，打点本身就会把测量带偏。
    /// 滚动条几何（solve 之后刷新；和 hitTest 一样读的是上一帧，够用）
    sb_track: [4]f32 = .{ 0, 0, 0, 0 },
    sb_thumb: [4]f32 = .{ 0, 0, 0, 0 },
    sb_view_h: f32 = 0,
    sb_max_scroll: f32 = 0,
    /// 正在拖滑块 + 按下点相对滑块顶部的偏移（保证抓哪儿拖哪儿，不跳）
    drag: bool = false,
    /// 在输入框里按住拖动：光标跟手、anchor 留在按下点 → 拉出选区。
    /// 和 `drag`（滚动条、外部拖拽）分开记，因为松手时的语义不同。
    sel_drag: bool = false,
    drag_grab: f32 = 0,
    /// 外部认领了这条拖拽手势（down 已被认领，move/up 不再走框架逻辑）
    drag_claimed: bool = false,
    drag_sid: u32 = 0,
    /// 上一次外发 `Event.move` 的坐标，同像素内的移动直接压掉
    last_ev_move: [2]f32 = .{ -99999, -99999 },
    /// 视图注入点。默认全 null，零开销（两个 `if` 判空就过去了）。
    view_hook: ViewHook = .{},

    /// 跟随系统应用外观（`followSystemTheme` 打开后为 true）。
    follow_system: bool = false,
    /// 最近一次读到的系统外观：true = 深色，null = 没读过/读不到。
    /// 用来判"值是没变"——系统会对一次切换连发好几条消息，没变就不该换板重绘。
    system_dark: ?bool = null,

    /// 外部渲染源的每帧前置钩子（内置 libmpv 就是走这个口子）。
    /// 在 `drawFrame` 最开头调，那时本帧还什么都没提交，往里画纹理最安全。
    /// 返回 true = 纹理内容变了 → 这帧按整屏脏处理（diff 只比结构，看不出纹理像素变化）。
    pre_frame: ?FrameHook = null,

    /// 下一个要发给外部的定时器 id（从 `hook_timer_base` 起单调增）
    hook_timer_next: usize = hook_timer_base,

    /// 事件回流：外部注入的视图点得动、敲得进、能被定时器叫醒。
    /// 一条事件只带最小信息，判不判断由消费方自己做。
    /// 滚轮事件。坐标是**客户区设备像素**（和 click 命中的口径完全一致，不除 scale），
    /// `delta` 是「格数」，正 = 向下滚（Windows 原始 120 一格、向下是负，这里已经翻正）。
    pub const Wheel = struct { x: f32, y: f32, delta: f32 };

    /// 拖拽阶段。`sid` 是按下那一刻命中的节点（没命中任何节点为 0）。
    pub const Drag = struct {
        phase: enum { start, move, end },
        x: f32,
        y: f32,
        sid: u32,
    };

    /// 纯移动（没按键），自绘 hover / 拖动预览用。
    pub const Move = struct { x: f32, y: f32 };

    /// 第十六批：拖进来的文件。`hdrop` 是系统给的 HDROP，**只有这次回调里有效**——
    /// 外部要留路径就当场用 `win32/drop.zig` 的 `count` / `path` 抄成自己的。
    pub const Drop = struct { hdrop: std.os.windows.HANDLE };

    /// 托盘事件。`addTray` 挂上图标之后才收得到。
    ///
    /// 注意：右键菜单由**框架**弹（`TrackPopupMenu`），选中项以 `.command` 报上来；
    /// 产品不用自己建菜单，也拿不到 `HMENU`。
    pub const TrayEvent = union(enum) {
        /// 左键单击（含键盘选中）。框架的默认动作是把窗口提到前台——
        /// `on_event` 返回 true 就跳过默认动作（想"点一下只弹浮层"就这么干）。
        click: void,
        /// 右键菜单选中了某一项，`cmd` 是注册时给的那个 id
        command: u32,
        /// 右键菜单已弹出又收起来了，什么也没选
        menu_closed: void,
        /// 点掉了气泡通知
        balloon_click: void,
    };

    /// 托盘的挂载参数。`items` 只在这里读一次，框架会把 label 拷走。
    pub const TrayOpts = struct {
        /// 图标 id：同一次运行里唯一即可（回调消息号由它算出来）
        id: u32 = 1,
        /// 悬停提示，空 → "zfly"
        tip: []const u8 = "",
        /// 单独的 `.ico`（托盘用系统小图标那一档）；空 → 借窗口图标
        icon_path: []const u8 = "",
        /// 右键菜单项（空 = 右键没反应）
        items: []const tray.Item = &.{},
    };

    pub const Event = union(enum) {
        /// 命中到的 sid（节点 id）。外部给自己节点编的 id 由外部自己比对。
        click: u32,
        /// 虚拟键码（就是 `WM_KEYDOWN` 的 `w_param`）。字符仍走 IME / `WM_CHAR`，这里只给键。
        key: u32,
        /// 定时器句柄 —— `App.setTimer` 返回的那个。
        timer: usize,
        /// 滚轮。返回 true 表示外部认领：框架不再动自己的 `scroll`、
        /// 不再走内建滚动与整屏重绘。外部自己决定画在哪、要不要 `markFullRedraw()`。
        wheel: Wheel,
        /// 拖拽。**认领 `start` 就认领了整条手势**：后续的 `move` / `end`
        /// 只发给外部，框架不再判焦点、不再拖内建滚动条、不再补发 `click`。
        drag: Drag,
        /// 纯移动。同一逻辑像素内重复的移动会被框架压掉（节流）。
        /// 认领后框架不再重算 hover。
        move: Move,
        /// 后台线程唤醒（可合并、可丢失）。不携带数据；外部在自己的队列里取结果。
        wake: void,
        /// 第十六批：拖放进来的文件。返回 true = 外部认领（框架不打印）；
        /// 无论认不认领，`hdrop` 都在回调之后立刻 `DragFinish`。
        drop: Drop,
        /// 托盘：左键单击 / 菜单选中 / 气泡点击。框架默认在左键单击时把窗口提到前台。
        tray: TrayEvent,
        /// 全局热键被按下（`RegisterHotKey` 登记的那个 id）。
        /// **只在窗口有焦点时才会走这条路**：热键命中与前台程序无关，但消息投给我们的窗口。
        hotkey: u32,
        /// 任务栏缩略图按钮被点击，值是 `ThumbButton.i_id`。
        /// 系统发的是 `WM_COMMAND`（`HIWORD = THBN_CLICKED`），不经过命中测试。
        thumb_click: u32,
    };

    /// 系统级变化。**不是用户操作**，是系统把设置改了：应用外观深浅、系统字体、系统颜色。
    ///
    /// 收到之后该做什么由产品决定（框架不知道你的调色板长什么样）：改自己的配色、
    /// 重算布局、然后 `requestFrame()`。框架自己只做"能自己兜住的那部分"——
    /// 比如跟随模式下换预设色板、字体变更时把字形缓存整批作废。
    pub const SystemEvent = union(enum) {
        /// 应用外观（`AppsUseLightTheme`）：true = 系统现在是深色
        theme_dark: bool,
        /// 系统字体/非客户区度量变了：字号、行高都会变，该重建自己的布局了
        font_changed: void,
        /// 系统颜色（3D 面板、窗口底色那一套）变了：走系统色的控件要重取
        colors_changed: void,
    };

    /// 消费方每帧可以插手的两个位置。
    ///
    /// 这两个指针**不持有 Allocator、不持有场景**，只是每帧被拿着调一次：
    /// 框架自己先把视图建完，再把这一帧的 `*scene.Scene` 交出去。
    /// 消费方往里加节点，节点就和框架的节点同在一棵树里，走同一套 layout / 裁剪 / diff / 命中表。
    ///
    /// 为什么是回调而不是「让消费方自己建整棵树」：
    /// `buildView` / `buildOverlays` / 命中表 / IME 全耦合 App 私有状态（`edit_focus`、`edit_avail`、
    /// 滚动偏移…），要整棵交出去就是整树接管模式的活。lite 版先给「往树上加」这个能力，
    /// 已经够消费方画自己的面板、列表、图片，不必等到视图彻底拆离。
    pub const ViewHook = struct {
        ctx: ?*anyopaque = null,
        /// 框架视图写完、**布局之前**调用：加进来的节点会参与 layout（flex 容器认得它们）。
        build: ?*const fn (ctx: ?*anyopaque, api: *ViewApi) void = null,
        /// 普通树布局完成、浮层求解之前调用：这里适合按已算好的矩形摆自己的浮层。
        overlay: ?*const fn (ctx: ?*anyopaque, api: *ViewApi) void = null,
        /// 浮层也解算完了之后调用：到了这一刻**所有**节点的 `rect` 才是最终的。
        ///
        /// 专治一类问题：节点是在 `.overlay` 里建的（比如自己那块面板上的滚动条），
        /// 那时 `solveOverlays` 还没跑，`rect` 还是零。要么在这一刻读出来存成数字，
        /// 要么永远读不到——场景 arena 每帧重建，节点指针带不到下一帧。
        ///
        /// 和 `.overlay` 的区别只有时机：`.overlay` 在 `solveOverlays` **之前**，
        /// 这里在**之后**。在这一刻再往场景里加节点是没用的（不会再布局了）。
        after_solve: ?*const fn (ctx: ?*anyopaque, api: *ViewApi) void = null,
        /// 事件分发。返回 true 表示外部已消费，框架不再处理这条事件。
        ///
        /// 两个约定：
        /// 1. 回调里 `api.scene` 是 **null** —— 事件发生时不在建树阶段，没有当帧的树可给。
        ///    要重绘调 `api.requestFrame()`（框架在消费后也会自动请求一帧）。
        /// 2. 别吞窗口三按钮（最小化/最大化/关闭）的 sid，吞了窗口就失去控制。
        on_event: ?*const fn (ctx: ?*anyopaque, api: *ViewApi, ev: *const Event) bool = null,
        /// 单行输入框里按了回车（`WM_KEYDOWN` 的 `VK_RETURN`，且那个框不是多行）。
        ///
        /// 参数是**这个输入框的 id**，就是 `editFocus` 传进来的那个。回调发生在**失焦之前**，
        /// 所以里面 `api.editText(id)` 还能读到这一行原文（切片是框架内部缓冲，要带走自己拷）。
        /// 返回 true 只表示"我处理了"，不影响失焦：单行框回车之后光标本来就不该留在里面。
        ///
        /// 为什么留这个口子：单行输入框的回车只有一个语义——提交。可提交之后该干嘛框架猜不到
        /// （搜一下？翻下一页？存盘？），只能问产品。以前这条按键被框架吃掉、只打一行日志
        /// （`[edit] enter wrote=0`），产品根本收不到，只能退而求其次在框旁边摆一颗按钮。
        on_edit_submit: ?*const fn (ctx: ?*anyopaque, api: *ViewApi, edit_id: u32) bool = null,
        /// 整树接管。非 null 时框架**不再建自己的 demo 视图，也不再建 demo 浮层**，
        /// 视图树整棵由消费方建（就是往 `api.scene` 里加节点）。
        ///
        /// **框架仍然全干活，只有一样不干：不画标题栏。** `buildView` 走到 takeover 就
        /// 直接 return，下面那段画自绘标题栏底色 + 三按钮的代码不会执行；而命中侧照旧——
        /// `hitNonClient` 仍把 `pt.y < titlebar_h` 判成 `HTCAPTION`，三按钮热区仍判 `HTCLIENT`，
        /// `windowCmd` 照旧下发。于是**不画就多出一条隐形死区**：客户区顶部 `titlebar_h` 的
        /// 点击被当成拖标题，屏幕上却什么都没画在那儿。
        ///
        /// 两条正确用法，选一条：
        /// - 自己画标题栏：`api.scene` 里从 y=0 铺满，三按钮自己摆、自己调 `windowCmd`；
        /// - 或者不要这条死区：`win.self_draw = false`，退回系统 caption。
        ///
        /// 其余的照旧：命中表（`Node.interactive` 设的 id 照样能点）、滚动条几何记账
        /// （消费方要填 `Refs.rail`/`thumb`，框架才知道滑块多长）、IME、三缓冲脏区账本、
        /// 帧统计、`setTimer` 定时器。
        ///
        /// 和 `.build` 的区别：`.build` 是「往框架视图上追加」，`.takeover` 是「替框架画整个视图」。
        /// 两个都设时 takeover 先跑，`.build` 仍会在它之后被调（想在自己树后面补东西就用它）。
        ///
        /// 产品级的浮层（下拉、tooltip、菜单）走 `.overlay`——那条路在接管模式下照常可用。
        takeover: ?*const fn (ctx: ?*anyopaque, api: *ViewApi) void = null,
        /// 系统级变化（外观深浅 / 字体 / 系统颜色）。回调里 `api.scene` 同样是 null，
        /// 改完自己的东西记得 `api.requestFrame()`。
        on_system: ?*const fn (ctx: ?*anyopaque, api: *ViewApi, ev: SystemEvent) void = null,
        /// 显卡设备丢了（驱动重置 / TDR / 切换独显 / 远程桌面断连）。
        ///
        /// 框架已经把整条 D3D 管线重建好了、图集也重传了，产品只需要做一件事：
        /// **把自己持有的纹理重新建一遍**。重建前拿到的 `TexId` 全部失效
        /// （槽位是空的，再画那张图只会是空白），所以正确做法是先
        /// `backend.releaseTexture(old)`（幂等，槽位已空就当无事）再用
        /// `createTextureRGBA8` 重新上传，然后 `api.requestFrame()`。
        ///
        /// 没挂这个回调也不至于崩：画面会缺掉那些图，直到产品自己发现。
        on_device_lost: ?*const fn (ctx: ?*anyopaque, api: *ViewApi, rebuilds: u32) void = null,
    };

    /// 外部渲染源（libmpv / 摄像头 / 自绘离屏）的帧前置钩子。
    ///
    /// 位置：`drawFrame` 第一行，早于建树、早于布局、早于 `backend.render()`。
    /// 返回 true 表示"我这张纹理的像素变了"，框架会把这一帧当整屏脏重绘 ——
    /// 场景 diff 只比节点结构，同一个 TexId 换了内容是看不出来的。
    pub const FrameHook = struct {
        ctx: ?*anyopaque = null,
        f: *const fn (ctx: ?*anyopaque) bool,
    };

    /// 注入回调拿到的这一帧句柄。`scene` 的生命周期只有这一帧：
    /// **不要存它**，下一帧是新的 Scene。
    ///
    /// 宿主是**类型擦除**的：`App` 的字段不算公开契约。字段改名、挪位置、拆结构时，
    /// 消费方不该跟着静默崩掉——所以这里只暴露一组显式访问器，需要什么补什么。
    /// 想加新能力，先加方法，别把 `host` 解出来用。
    pub const ViewApi = struct {
        /// 类型擦除的宿主。只用来回传给本结构的方法，**别自己 @ptrCast**。
        host: ?*anyopaque = null,
        /// 建树阶段是当帧的树；事件回调里是 **null**（没有当帧的树）。
        scene: ?*scene.Scene,
        /// 当前 DPI 缩放系数（布局单位 → 设备像素）。消费方自己算尺寸时乘它。
        scale: f32,
        /// 本帧客户区尺寸（**像素**，不含标题栏）。建树阶段就是本帧的值，不用等 solve。
        ///
        /// 需要"视口高"才能决定建几行的地方（`vlist.view_h` 这类），拿 `client_h`
        /// 减掉自己已知的固定 chrome 高度即可 —— **不要回读上一帧的 solve 结果**，
        /// 那会平白多一帧延迟，窗口 resize 的那一帧还会露白。
        /// 事件回调里同样是当前客户区尺寸（`WM_SIZE` 之后已更新）。
        client_w: f32 = 0,
        client_h: f32 = 0,
        /// 本帧的引用表。**建树阶段有，事件回调里是 null**（那时没有当帧的树）。
        /// 消费方通过下面的 `mark*` 写入，不要自己解 `*ViewRefs` 的字段。
        refs: ?*ViewRefs = null,

        fn hostApp(self: *ViewApi) *App {
            return @ptrCast(@alignCast(self.host.?));
        }

        // ---- 回填给框架的指认（整树接管时用）----
        //
        // 这几个方法只写不读。事件回调里 `refs` 是 null，调了等于没调。
        // 不回填不算错：只是对应的框架交互不会有反应。

        /// 侧栏滚动条：轨道 + 滑块 + 视口高 / 可滚距离。
        /// 框架靠它算滑块长度、按住拖多快、滚轮翻多少。
        pub fn markSidebar(self: *ViewApi, rail: ?*scene.Node, thumb: ?*scene.Node, view_h: f32, max_scroll: f32) void {
            const r = self.refs orelse return;
            r.rail = rail;
            r.thumb = thumb;
            r.view_h = view_h;
            r.max_scroll = max_scroll;
        }

        /// 列表容器 + 当前 hover 的行。框架用 `list.scroll_y` 把 hover 行的
        /// 屏幕坐标算准（列表自己滚了，节点 rect 是内容坐标）。
        pub fn markList(self: *ViewApi, list: ?*scene.Node, hover_row: ?*scene.Node) void {
            const r = self.refs orelse return;
            r.list = list;
            r.hover_row = hover_row;
        }

        /// 顶栏菜单按钮：框架按它的矩形弹菜单。
        pub fn markMenuButton(self: *ViewApi, node: ?*scene.Node) void {
            const r = self.refs orelse return;
            r.menu_btn = node;
        }

        /// 输入框本体：文本起点、点击定位光标、横向滚动都靠它的矩形。
        pub fn markEditBox(self: *ViewApi, node: ?*scene.Node) void {
            const r = self.refs orelse return;
            r.edit_box = node;
        }

        // ---- 框架状态（只读）----

        /// 客户区尺寸（设备像素）。resize 之后会变，别跨帧存。
        pub fn size(self: *ViewApi) [2]u32 {
            return self.hostApp().size;
        }

        /// 主题与度量（只读）。`cfg.theme` 是颜色，`cfg.metrics` 是尺寸。
        pub fn cfg(self: *ViewApi) *const theme.Config {
            return &self.hostApp().cfg;
        }

        /// 主题与度量的**可写**句柄（第三十三批：外部应用做「深色模式」必须有这条路）。
        ///
        /// 为什么要开这个口：`cfg` 一直是 `*const`，外部应用想在运行时换配色，
        /// 只能自己在视图里塞一份色板、把所有 `ctx.cfg.theme.xxx` 替换掉——那是
        /// 让每个消费方复制一遍主题系统，不是框架该有的样子。
        ///
        /// 约定（写的人自己负责）：
        /// - 改完要么 `markFullRedraw()`、要么下一帧本来就会来，否则脏区账本不知道；
        /// - **别在 build 进行到一半时改 `metrics`**：同一帧里已经有兄弟节点按旧尺寸
        ///   算过 rect 了，会得到一张「上半截旧尺寸、下半截新尺寸」的图。换尺寸请
        ///   在事件里改，然后 `requestFrame`。
        /// - 颜色随便改，同一帧内改都不影响几何。
        pub fn cfgMut(self: *ViewApi) *theme.Config {
            return &self.hostApp().cfg;
        }

        /// 当前 hover 的 sid（没有就是 null）。视图拿它上色。
        pub fn hover(self: *ViewApi) ?u32 {
            return self.hostApp().hover;
        }

        /// 当前**按住**的 sid（鼠标左键按下且还没抬起）。滑块的拖拽靠它。
        pub fn pressed(self: *ViewApi) ?u32 {
            return self.hostApp().pressed;
        }

        /// 当前键盘焦点的 sid。焦点是「与 hover 独立的另一条状态线」：
        /// 鼠标点一下会把它移过去，不代表要保持悬停。
        pub fn focused(self: *ViewApi) ?u32 {
            return self.hostApp().focus;
        }

        /// 焦点环要不要画：`focused and focus_visible`，照 MyGo 的口径——
        /// 键盘（Tab/方向键）把焦点移过来才画，鼠标点出来的焦点不画。
        pub fn focusVisible(self: *ViewApi) bool {
            return self.hostApp().focus_visible;
        }

        /// 设置焦点（消费方自己造控件时的唯一口子）。
        ///
        /// `visible` 就是"这个焦点是键盘带来的吗"：键盘来的传 true（画焦点环），
        /// 程序初始化/鼠标给的传 false。传 `id = null` 是清焦点。
        /// 不会自动请求重绘，改完自己 `requestFrame()`。
        pub fn setFocus(self: *ViewApi, id: ?u32, visible: bool) void {
            const a = self.hostApp();
            a.focus = id;
            a.focus_visible = visible;
        }

        /// 量字上下文。null 表示字形系统还没起来（极早期）。
        /// 它只保证在**本帧**有效（每帧 beginFrame 会换 LRU 账本）。
        pub fn text(self: *ViewApi) ?*text_mod.Text {
            const a = self.hostApp();
            return if (a.text) |*t| t else null;
        }

        /// 四条文字渲染管线里的第 `i` 条（0..3），第一次要的时候才建。
        ///
        /// 图集、后端、字形缓存都是引擎资源，消费方自己造不出来，只能从这儿拿；
        /// 拿到的东西和主实例共用同一张图集，只是覆盖率表 / gamma / 膨胀不同，
        /// 用来做"同文同色、只换管线"的画面比对。`i` 越界或字形系统没起来返回 null。
        pub fn textVariant(self: *ViewApi, i: usize) ?*text_mod.Text {
            const a = self.hostApp();
            if (i >= a.tv.len) return null;
            if (a.tv[i] == null) {
                const sheet = a.sheet orelse return null;
                a.initTextVariants(a.backing, sheet) catch return null;
            }
            return if (a.tv[i]) |*t| t else null;
        }

        /// 是不是在压测模式（`ZFLY_BENCH=1`）：视图可以往 stderr 打数字。
        pub fn bench(self: *ViewApi) bool {
            return self.hostApp().stat.bench_on;
        }

        /// 是否自绘标题栏：客户区顶端那段归视图自己画。
        pub fn selfDraw(_: *ViewApi) bool {
            return g_self_draw;
        }

        // ---- 需要写回框架状态的 ----

        /// 滚动偏移的指针。视图契约（`Ctx.scroll` 那一类）要求"视图写回滚动位置"时用。
        /// **只在本帧内有意义**，别存。
        pub fn scrollPtr(self: *ViewApi) *f32 {
            return &self.hostApp().scroll;
        }

        /// 换页 / 换数据必须整屏重绘：partial 只刷脏区会在新页面上留上一页的像素。
        pub fn markFullRedraw(self: *ViewApi) void {
            const a = self.hostApp();
            a.force_full = true;
            a.needs_frame = true;
        }

        /// 自报一块真正的脏区（逻辑像素，客户区坐标，含标题栏时仍是客户区原点）。
        ///
        /// 产品侧通常比框架更清楚"我把哪一条带换了内容"——虚拟化滚动列表滚一格，
        /// 真正变的就是"视口那一横带 + 滚动条"两块；从节点反推要么漏（滚出视口的
        /// 那一带没图元认领）、要么保守成整屏。自报这两块，比 `markFullRedraw()` 便宜一个数量级。
        ///
        /// `w`/`h` 传 0 或负数会被忽略。同一帧调多次会累加，最多攒 8 块，再多就并进第一块
        /// （并只会多画，不会少画）。跨帧不保留：算完这一帧的脏区就清空。
        pub fn markDirtyRect(self: *ViewApi, x: f32, y: f32, w: f32, h: f32) void {
            if (w <= 0 or h <= 0) return;
            const a = self.hostApp();
            if (a.ext_dirty_n < a.ext_dirty.len) {
                a.ext_dirty[a.ext_dirty_n] = .{ x, y, w, h };
                a.ext_dirty_n += 1;
            } else {
                const e = &a.ext_dirty[0];
                const x1 = @max(e[0] + e[2], x + w);
                const y1 = @max(e[1] + e[3], y + h);
                e[0] = @min(e[0], x);
                e[1] = @min(e[1], y);
                e[2] = x1 - e[0];
                e[3] = y1 - e[1];
            }
            a.needs_frame = true;
        }

        /// 建一张全彩纹理：像素行主序、sRGB 编码的 RGBA8（len 必须 = w*h*4）。
        /// 失败返回错误，调用方自己降级（画占位框之类）。
        pub fn createTexture(self: *ViewApi, w: u32, h: u32, rgba: []const u8) !backend_mod.TexId {
            return self.hostApp().createTexture(w, h, rgba);
        }

        /// 释放纹理。真正回收延后 2 帧（三缓冲下本帧刚提交的 batch 可能还在 GPU 队列里），
        /// 所以"释放后立刻重建同尺寸"是安全的。
        pub fn releaseTexture(self: *ViewApi, id: backend_mod.TexId) void {
            self.hostApp().releaseTexture(id);
        }

        /// 外部纹理 mip 链上限（1..8）。缩略图页面调 4：采样只用到前几级，
        /// 后面几级纯属白烧 CPU + 显存。默认 8，不调就是老行为。
        pub fn setTexMipCap(self: *ViewApi, n: u32) void {
            self.hostApp().setTexMipCap(n);
        }

        /// 请求再出一帧。注入的内容变了要调它，否则画面停在上一帧。
        pub fn requestFrame(self: *ViewApi) void {
            self.hostApp().needs_frame = true;
        }

        /// 本窗口句柄的整数值，交给 `netWorker.Worker.wake_hwnd` 用：后台线程拿到之后，
        /// 每条结果落袋都会投一条 `wake_msg` 主动叫醒界面，界面不用靠点击、也不用满帧
        /// `requestFrame()` 空转来把结果收上来。窗口还没建好时返回 0（= 不唤醒）。
        pub fn wakeHwnd(self: *ViewApi) usize {
            const hwnd = self.hostApp().win.hwnd orelse return 0;
            return @intFromPtr(hwnd);
        }

        /// 线程安全唤醒。只 PostMessage，不排队；多次调用可合并为一次唤醒。
        pub fn wake(self: *ViewApi) void {
            const hwnd = self.hostApp().win.hwnd;
            _ = win32.PostMessageW(hwnd, WM_APP_WAKE, 0, 0);
        }

        // ---- 外部视图的文本输入 ----

        /// 给某个 hit_id 领一个编辑内核（惰性创建，最多 `ext_edit_slots` = 16 个；
        /// 满了返回 null 并打一行 `[edit] 外部输入框槽位已满…`，`id == 0` 也返回 null）。
        /// 同一个 id 重复领返回同一个实例。
        /// 返回的指针由框架持有，**别存**，要用的时候再取一次。
        ///
        /// 拿到之后 `multiline` 之类的字段可以直接改：它就是一个普通 `Editor`。
        pub fn editBind(self: *ViewApi, id: u32) ?*text_edit.Editor {
            return self.hostApp().extBind(id);
        }

        /// 把字符 / IME / 剪贴板 / 编辑键的目标切到这个 id（id 没绑过会顺手绑）。
        /// 传 `null` = 交还框架：外部目标退出编辑态，路由回到框架内建输入框。
        ///
        /// 语义按「同一时刻只有一个编辑目标」做：切过去就开编辑焦点、起来光标计时器。
        /// Esc / Tab / 单行回车仍由框架收掉并退出编辑（外部想自己处理这几个键，
        /// 就在 `on_event` 的 `.key` 里先认领——事件先给外部）。
        pub fn editFocus(self: *ViewApi, id: ?u32) void {
            const a = self.hostApp();
            if (id) |sid| {
                if (a.extBind(sid) == null) return;
                a.edit_target = sid;
                a.setEditFocus(true);
            } else if (a.edit_target != null) {
                a.setEditFocus(false); // 里面会把 edit_target 清掉
                std.debug.print("[edit] 外部输入框交还框架\n", .{});
            }
        }

        /// 当前编辑目标是哪个外部 id；没在编辑、或焦点在框架内建输入框时为 null。
        pub fn editFocused(self: *ViewApi) ?u32 {
            const a = self.hostApp();
            if (!a.edit_focus) return null;
            return a.edit_target;
        }

        /// 读外部编辑框的文本（没绑定过返回空串）。切片指向框架内部缓冲，别存。
        pub fn editText(self: *ViewApi, id: u32) []const u8 {
            const e = self.hostApp().extEditor(id) orelse return "";
            return e.text();
        }

        /// 整体替换外部编辑框的文本，光标落到末尾、清选区（超容量按内核规则截断）。
        pub fn editSetText(self: *ViewApi, id: u32, s: []const u8) void {
            const a = self.hostApp();
            const e = a.extBind(id) orelse return;
            e.setText(s);
            a.needs_frame = true;
        }

        /// 报 IME 锚点：客户区设备像素，就是外部自己画的那个光标位置。
        /// 中文候选窗会贴在它旁边；不报就沿用上一次的值（默认 0,0）。
        pub fn editCaret(self: *ViewApi, x: f32, y: f32) void {
            self.hostApp().ext_caret = .{ x, y };
        }

        /// 光标闪烁相位：外部自己画光标时读它（框架的计时器照旧只管开关）。
        pub fn caretOn(self: *ViewApi) bool {
            return self.hostApp().caret_on;
        }

        /// 给消费方用：按 DPI 缩放把「逻辑像素」换成布局单位。
        pub fn px(self: *ViewApi, v: f32) f32 {
            return v * self.scale;
        }

        /// 注册一个周期定时器（毫秒），到点给 `ViewHook.on_event` 发 `Event.timer{句柄}`。
        /// 返回句柄（≥100），交给 `killTimer` 注销；0 = 开不出来。
        ///
        /// 只适合秒级节奏的事（二维码轮询、自动保存）：底下是 `WM_TIMER`，精度约 15 ms。
        /// 句柄不复用（单调递增，上限 0xffff），别在每帧里注册。
        pub fn setTimer(self: *ViewApi, ms: u32) usize {
            return self.hostApp().setTimer(ms);
        }

        /// 注销 `setTimer` 的句柄。传 0、100 以下的、已注销过的都安全无副作用。
        pub fn killTimer(self: *ViewApi, h: usize) void {
            self.hostApp().killTimer(h);
        }
    };

    /// 把客户区调到 `want_w × want_h`（已乘过 DPI 缩放）。
    /// Win32 的 `CreateWindowExW` 收的是**外框**尺寸，而产品关心、布局用的都是客户区：
    /// 自绘标题栏下两者恰好相等，原生标题栏会差一圈。这里不猜边框多宽，
    /// 建完窗量一次真实客户区，按差额把外框补上去——量出来的永远比猜的准。
    fn applyDesignSize(self: *App, want_w: i32, want_h: i32) void {
        const cs = self.win.clientSize();
        const cw: i32 = @intCast(cs[0]);
        const ch: i32 = @intCast(cs[1]);
        const dw = want_w - cw;
        const dh = want_h - ch;
        if (dw == 0 and dh == 0) return;
        var wr: win32.RECT = undefined;
        if (win32.GetWindowRect(self.win.hwnd, &wr) == 0) return;
        const w = (wr.right - wr.left) + dw;
        const h = (wr.bottom - wr.top) + dh;
        _ = win32.SetWindowPos(self.win.hwnd, null, wr.left, wr.top, w, h, 0x0004); // SWP_NOZORDER
        std.debug.print("[win] 客户区 {d}x{d} 与设计尺寸 {d}x{d} 不符，外框补到 {d}x{d}\n", .{ cw, ch, want_w, want_h, w, h });
    }

    /// `io` 传 null 表示不读外部配置，只用 `theme.Config` 的默认值。
    pub fn create(backing: std.mem.Allocator, io: ?std.Io) !*App {
        return createWith(backing, io, .{});
    }

    /// 带产品默认值（`base`）的创建入口。优先级从低到高：
    /// `base`（产品源码里写死的默认） < `zfly.ini`（用户覆盖） < `[Window]` 里上次的位置/尺寸。
    ///
    /// 为什么需要这条：产品要写"我的窗口默认 1184×700、最小 900×520"，
    /// 以前只有两条路——要么吃框架默认值，要么往 exe 旁边铺一份 `zfly.ini`。
    /// 后者是构建产物目录、而且框架自己往里写 `[Window]` 用户位置，
    /// 产品常量写进用户配置文件语义是反的，打包漏拷还会静默回默认。
    ///
    /// 尺寸口径：`metrics.win_w / win_h / min_w / min_h` 一律是**客户区逻辑像素**，
    /// 建窗时乘 DPI 缩放，建完窗再量一次客户区把窗框差额补掉（`applyDesignSize`）。
    pub fn createWith(backing: std.mem.Allocator, io: ?std.Io, base: theme.Config) !*App {
        const cfg: theme.Config = if (io) |i| theme.loadInto(i, backing, base) else base;

        // 第二十批：无障碍需要 COM。LresultFromObject 走的是 CoMarshalInterface，
        // 线程没初始化过 COM 时它只能返回一个"裸指针"，别的进程（读屏）拿到也 QI 不动。
        // 放在 create 最前面：多窗口时每窗口一次，CoUninitialize 在 destroy 里配平。
        const coinit_hr = win32.OleInitialize(null);
        _ = coinit_hr; // RPC_E_CHANGED_MODE 也算已初始化，照样能封送
        win32.enableDpiAwareness();
        // 自绘标题栏的决定要先于窗口创建：WM_NCCALCSIZE 在 CreateWindowExW 里就会到，
        // 那时 g_app 还是 null，只能靠这个模块级开关
        g_self_draw = cfg.win.self_draw;
        // ini 里存的上次窗口位置 / 尺寸；没有有效记录就按工作区居中。
        // 参照 Go 版（mygo 的 StateKey）：尺寸夹到工作区，位置必须落在屏内，
        // 首次启动居中——这样换显示器/改分辨率之后，窗口不会跑到屏幕外面去。
        const placement = theme.readPlacement(backing, io);
        // 建窗前的缩放：`win_w/win_h/min_*` 是逻辑像素，必须乘上去，
        // 否则 125% 桌面上产品写的 1184 只得到 1184 物理像素（看起来小一圈）。
        // 建完窗还会按窗口真实 DPI 复核一次（多屏不同缩放的情况）。
        const dpi0: f32 = win32.systemDpiScale();
        const wa = win32.primaryWorkArea();
        const wa_w: i32 = wa.right - wa.left;
        const wa_h: i32 = wa.bottom - wa.top;
        const min_w: i32 = @intFromFloat(cfg.metrics.min_w * dpi0);
        const min_h: i32 = @intFromFloat(cfg.metrics.min_h * dpi0);
        var win_w: i32 = @intFromFloat(cfg.metrics.win_w * dpi0);
        var win_h: i32 = @intFromFloat(cfg.metrics.win_h * dpi0);
        if (win_w < min_w) win_w = min_w;
        if (win_h < min_h) win_h = min_h;
        if (wa_w > 0 and win_w > wa_w) win_w = wa_w;
        if (wa_h > 0 and win_h > wa_h) win_h = wa_h;
        var win_x: i32 = wa.left + @divTrunc(@max(0, wa_w - win_w), 2);
        var win_y: i32 = wa.top + @divTrunc(@max(0, wa_h - win_h), 2);
        const placement_rect: win32.RECT = if (placement.present) blk: {
            // 上次的位置可能属于**另一块屏**（换显示器、拔掉副屏、改分辨率）。
            // 所以按"那个点落在的屏"的工作区夹回来，至少留下 120×40 的可抓握区域。
            const mon_wa = win32.workAreaAt(
                placement.x + @divTrunc(placement.w, 2),
                placement.y + 24,
            );
            const c = win32.clampToWorkArea(placement.x, placement.y, placement.w, placement.h, mon_wa, min_w, min_h, 120, 40);
            win_w = c.w;
            win_h = c.h;
            win_x = c.x;
            win_y = c.y;
            if (c.x != placement.x or c.y != placement.y or c.resized) {
                std.debug.print("[win] 上次位置 {d},{d} {d}x{d} 不在屏内，夹到 {d},{d} {d}x{d}\n", .{
                    placement.x, placement.y, placement.w, placement.h, win_x, win_y, win_w, win_h,
                });
            }
            break :blk .{ .left = win_x, .top = win_y, .right = win_w, .bottom = win_h };
        } else .{ .left = win_x, .top = win_y, .right = win_w, .bottom = win_h };
        std.debug.print("[win] 工作区 {d},{d} {d}x{d} → 窗口 {d},{d} {d}x{d}（{s}）\n", .{
            wa.left, wa.top, wa_w,  wa_h,
            win_x,   win_y,  win_w, win_h,
            if (placement.present) "还原上次位置" else "首次居中",
        });
        const win = try win32.Window.create(
            backing,
            "ZflyMain",
            cfg.title,
            win_w,
            win_h,
            placement_rect,
            wndProc,
        );

        const self = try backing.create(App);
        errdefer backing.destroy(self);

        // 标题栏：零开销的暗色开关先上；自定义底色只有 Win11 22H2+ 认，失败就退回暗色
        if (cfg.win.caption_dark) {
            _ = win32.setCaptionDark(win.hwnd, true);
        }
        if (cfg.win.caption_color[3] > 0) {
            const c = cfg.win.caption_color;
            const r: u8 = @intFromFloat(@round(c[0] * 255.0));
            const g: u8 = @intFromFloat(@round(c[1] * 255.0));
            const b: u8 = @intFromFloat(@round(c[2] * 255.0));
            if (!win32.setCaptionColor(win.hwnd, r, g, b)) {
                std.debug.print("[win] caption_color 不受支持（需 Win11 22H2 / 22621+），已退回暗色\n", .{});
            }
        }

        // 第十六批：让窗口收拖放（DragAcceptFiles 只登记一次，重复无害）
        drop.accept(win.hwnd);

        self.* = .{
            .win = win,
            .arena = FrameArena.init(backing),
            .backing = backing,
            .cfg = cfg,
            // 留一份 io：点卡片时要在事件里发起请求
            .io = io,
        };
        // 默认先挂系统「应用」图标：不设的话任务栏和 Alt+Tab 里是一张白纸。
        // 消费方想用自己的图标，`setWindowIconPath` 会在之后覆盖掉这一对句柄。
        if (icon.systemDefault()) |ic| {
            icon.apply(win.hwnd, ic);
            self.hicon = ic;
        }
        // demo 输入框切到多行编辑。单行路径在 buildView 里原样保留
        // （`Editor.multiline = false` 时行为与旧单行版本一致，老测试全过）
        self.editor.multiline = true;
        self.scale = win.dpiScale();
        // 调试用：ZFLY_SCALE 强制首帧缩放，模拟 125%/150% 桌面而不改系统设置
        if (envScaleOverride()) |fs| {
            std.debug.print("[dpi] 缩放被 ZFLY_SCALE 覆盖为 {d:.2}（系统 {d:.2}）\n", .{ fs, win.dpiScale() });
            self.scale = fs;
        }
        self.size = win.clientSize();
        self.frame_px = win32.frameInsetForDpi(@intCast(win.dpi()));
        // 尺寸口径收在"客户区"：产品写的是排版宽度，不是窗框外沿。
        // 只有首次居中时才按设计尺寸校正——用户上次拖出来的尺寸优先级最高。
        if (!placement.present) {
            const want_w: i32 = if (@abs(self.scale - dpi0) > 0.001)
                @intFromFloat(cfg.metrics.win_w * self.scale)
            else
                win_w;
            const want_h: i32 = if (@abs(self.scale - dpi0) > 0.001)
                @intFromFloat(cfg.metrics.win_h * self.scale)
            else
                win_h;
            self.applyDesignSize(want_w, want_h);
            self.size = win.clientSize();
        }
        // 记录器在窗口尺寸/缩放定下来之后开局，丢一行 head 当台头
        self.rec = flight.Recorder.open(backing, io);
        if (self.rec.on) self.recHead();
        var b = try Backend.init(win.hwnd, self.size[0], self.size[1]);

        // 程序化图集 + 字形图集共用一张：图标先占位，字形按需往上贴。
        // 边长可配（metrics.atlas_px），默认 1024×1024、最小 256（再小连图标都放不下）；
        // 想压回收路径就配 512/256，见 README「图集回收」一节（#25）
        const atlas_px: u32 = @intFromFloat(@max(256.0, @round(self.cfg.metrics.atlas_px)));
        const sheet = try backing.create(atlas.Sheet);
        sheet.* = try atlas.Sheet.init(backing, atlas_px, atlas_px);
        errdefer {
            sheet.deinit();
            backing.destroy(sheet);
        }
        // 图标按显示尺寸预烘三档（28 / 64 / 112），不用 mipmap 也不会把
        // 128 里的细斜纹缩到 28 时出摩尔纹（#31）。
        // 图集很小的时候（压测用）把最大档压到 1/4 边长，否则光是 112 档图标
        // 就要占满好几行，图集里剩不下给字形的空间。
        if (atlas_px < 512) {
            const cap = @max(16, atlas_px / 5);
            for (&self.icon_sizes) |*sz| sz.* = @min(sz.*, cap);
        }
        for (0..4) |i| {
            for (self.icon_sizes, 0..) |sz, k| {
                self.icons[i][k] = try sheet.addIcon(iconKinds[i], sz);
            }
        }
        // 软影贴图：贴在浮层/面板背后，顶点色染黑即可（零额外 pass、零额外 RT）
        self.shadow = try sheet.addShadow(@min(64, atlas_px / 6), 12);
        try b.setAtlas(sheet.width, sheet.height, sheet.pixels);
        self.sheet = sheet;

        self.backend = b;
        self.text = try text_mod.Text.init(backing, sheet, &self.backend.?);
        // 覆盖率 gamma（P1）：后缓冲是 sRGB、混合在线性空间，而系统在 sRGB 空间混字，
        // 两者对同一份覆盖率的亮度差三四成 —— 边缘发雾就是这么来的。
        // 极性决定曲线方向：深底亮字 0.7、浅底暗字 0.55（旧注释写的 2.0 是坏的，
        // 它会把 13px 真机字的字芯压断）。数值与实测依据只看 `applyTextGamma`，
        // 这里不再复述——两边各写一份才会写反。
        // `ZFLY_TEXT_GAMMA=<数>` 可覆盖（1 = 恒等，用来 A/B 对比）。
        self.applyTextGamma();
        // 验收页开关归面板自己（`Ui.init`）；框架这里只补"文字对比实例"这种要引擎资源的。
        self.ui = Ui.init();
        // 卡死自证：只在 `ZFLY_WATCHDOG=1` 时开。每次启动重开（truncate），
        // 卡住后看最后一行就知道停在哪一段。草稿文件不进仓库，见 .gitignore。
        if (envOn("ZFLY_WATCHDOG")) {
            if (io) |i| {
                self.wd = std.Io.Dir.cwd().createFile(i, "zfly_watchdog.log", .{}) catch null;
            }
            if (self.wd == null) std.debug.print("[wd] 开关开了但文件建不出来，自证不可用\n", .{});
        }
        // 模态期出帧探针（`ZFLY_MODAL_PROBE=1`）：对话框开着的时候每拍都要一帧。
        // 只给验收用 —— 真实产品里"要不要帧"由动画/视频/图片回调自己决定。
        {
            var ttbuf: [16]u16 = undefined;
            if (win32.GetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_MODAL_PROBE"), &ttbuf, ttbuf.len) > 0 and ttbuf[0] == '1') {
                self.modal_probe = true;
                std.debug.print("[dialog] 模态期出帧探针已开（每拍强置一帧，用于量帧率）\n", .{});
            }
        }
        // 验收钩子：ZFLY_TEST_IMAGE=1 时造一张 512×512 四象限图，
        // 缩到 100×100 显示，用来肉眼校色 + 查 mip/线性过滤。默认不加载。
        {
            var envbuf: [64]u16 = undefined;
            if (win32.GetEnvironmentVariableW(@ptrCast(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_TEST_IMAGE")), &envbuf, envbuf.len) > 0 and envbuf[0] == 49) {
                self.buildTestImage() catch |e| std.debug.print("[w04] 示例纹理失败: {t}\n", .{e});
            }
        }

        g_app = self;
        // 第十九批：把 App 绑到窗口（GWLP_USERDATA），wndProc 按窗口找 App，
        // 单一 g_app 只在绑上之前兜底（CreateWindowExW 里的早期消息）。
        _ = win32.SetWindowLongPtrW(self.win.hwnd, win32.GWLP_USERDATA, @intCast(@intFromPtr(self)));
        registerApp(self);
        // 第二十三批：自写输入法模式（`ZFLY_OWN_IME=1`）：把系统 IME 从窗口上摘下来，
        // 之后 WM_CHAR 收到的都是原始字母，拼音/候选/上屏全由我们自己管。
        if (envOn("ZFLY_OWN_IME")) {
            self.own_ime = true;
            self.own_himc = ime.detachIme(self.win.hwnd);
            std.debug.print("[own-ime] 系统 IME 已解除关联 himc={any}\n", .{self.own_himc});
        }
        // 第 1 步：这里**不**显示窗口。先让后端、字体图集、首帧都就绪，
        // 由 run() 在首帧呈现后 show —— 用户不会先看到一块空白窗口干等。
        boot_created_ms = bootElapsedMs();
        return self;
    }

    /// 第二十批：WM_GETOBJECT 来了才建 root 对象——没开读屏时一分钱不花。
    fn accessible(self: *App) *uia.Obj {
        if (self.acc_root) |r| return r;
        const r = uia.createRoot(.{
            .ctx = @ptrCast(self),
            .count = accCount,
            .name = accName,
            .role = accRole,
            .state = accState,
            .rect = accRect,
            .focus = accFocus,
            .focusChild = accFocusChild,
            .activate = accActivate,
            .value = accValue,
        });
        self.acc_root = r;
        return r;
    }

    /// 客户区左上角的屏幕坐标：无障碍报的是屏幕像素，不是客户区像素
    fn clientOrigin(self: *App) win32.POINT {
        var p: win32.POINT = .{ .x = 0, .y = 0 };
        _ = win32.ClientToScreen(self.win.hwnd, &p);
        return p;
    }

    /// 卡死自证：往 `zfly_watchdog.log` 追加一行 `<ns> <stage> f=<frames>`。
    /// 用同步 writeAll 直接落盘（不经过 stderr 缓冲），进程卡死也不会丢最后一行。
    fn wdStamp(self: *const App, stage: []const u8) void {
        const f = self.wd orelse return;
        const io = self.io orelse return;
        var buf: [160]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{d} {s} f={d}\n", .{ win32.nowNs(), stage, self.frames }) catch return;
        f.writeStreamingAll(io, line) catch {};
    }

    pub fn destroy(self: *App, backing: std.mem.Allocator) void {
        if (self.wd) |f| {
            if (self.io) |io| f.close(io);
        }
        self.wd = null;
        // 托盘图标属于 Explorer，不属于窗口：窗口死了它不会自己消失，必须显式摘掉
        self.removeTray();
        // 全局热键不注销就会一直占着那个组合，直到进程退出
        var hi: usize = 0;
        while (hi < self.hotkey_n) : (hi += 1) _ = hotkey_mod.unregister(self.win.hwnd, self.hotkeys[hi]);
        self.hotkey_n = 0;
        self.clearTaskbarOverlay();
        self.taskbar.deinit();
        // 窗口没了，图标句柄和单实例互斥体都要放；互斥体晚放一秒，
        // 后启动的进程就会以为自己是第一个。
        self.hicon.destroy();
        self.hicon = .{};
        single.closeHandle(self.inst_mutex);
        self.inst_mutex = null;
        // 第二十三批：自写输入法模式下把系统 IME 还回窗口（不然同一进程里下一个窗口
        // 会继承"没有输入法"的状态）
        if (self.own_ime) ime.attachIme(self.win.hwnd, self.own_himc);
        unregisterApp(self);
        if (g_app == self) g_app = null;
        _ = win32.SetWindowLongPtrW(self.win.hwnd, win32.GWLP_USERDATA, 0);
        // 第二十批：读屏那边可能还攥着引用，但窗口都没了；我们持有的这份放掉即可
        if (self.acc_root) |r| {
            uia.dropRoot(r);
            self.acc_root = null;
        }
        win32.OleUninitialize();
        // 收尾把记录器关上，并报一行总账，脚本拿它确认"真的在记"
        if (self.rec.on) {
            self.rec.line("{{\"k\":\"end\",\"frames\":{d},\"roll\":\"{x}\"}}", .{ self.frames, self.rec.roll });
            std.debug.print("[rec] 记录收尾：{d} 行，roll={x}\n", .{ self.rec.lines, self.rec.roll });
        }
        self.rec.close();
        self.prev_snaps.deinit(backing);
        self.hit_list.deinit(backing);
        self.next_snaps.deinit(backing);
        // 四条对比管线是同一个后端的兄弟实例，必须比 backend 先释放。
        for (&self.tv) |*slot| {
            if (slot.*) |*t| t.deinit();
        }
        if (self.text) |*t| t.deinit();
        if (self.backend) |*b| b.deinit();
        if (self.sheet) |s| {
            s.deinit();
            backing.destroy(s);
        }
        self.arena.deinit();
        backing.destroy(self);
    }

    /// 验收用：512×512 四象限 + 中心圆（像素直接写 sRGB 值，肉眼就能对色）
    fn buildTestImage(self: *App) !void {
        const n: u32 = 512;
        const px = try std.heap.page_allocator.alloc(u8, @intCast(@as(usize, n) * n * 4));
        defer std.heap.page_allocator.free(px);
        var y: u32 = 0;
        while (y < n) : (y += 1) {
            var x: u32 = 0;
            while (x < n) : (x += 1) {
                const i = (y * n + x) * 4;
                const cx: f32 = @as(f32, @floatFromInt(x)) - 256.0;
                const cy: f32 = @as(f32, @floatFromInt(y)) - 256.0;
                if (cx * cx + cy * cy < 100.0 * 100.0) {
                    px[i] = 245;
                    px[i + 1] = 245;
                    px[i + 2] = 245;
                } else {
                    const left = x < n / 2;
                    const top = y < n / 2;
                    px[i] = if (left) 230 else 40;
                    px[i + 1] = if (top) 60 else 200;
                    px[i + 2] = if (left) 60 else 230;
                }
                px[i + 3] = 255;
            }
        }
        self.test_tex = try self.createTexture(n, n, px);
    }

    /// 覆盖率 gamma 表（P1）：交错的 sRGB 后缓冲 + 线性混合，必须把覆盖率折一次，
    /// 观感才对得上系统（GDI / DirectWrite 在 sRGB 空间混字）。
    ///
    /// 极性靠「字色 vs 底色谁更亮」判：
    /// - 深底亮字（暗色主题）→ 指数 0.7，把中间覆盖率提成实笔；
    /// - 浅底暗字（亮色主题）→ 指数 0.55，提亮。
    ///
    /// 暗色 2.0 → 0.7 的依据（1100x720 demo、真屏幕 `CopyFromScreen`、左栏 168x720 静态区、
    /// 四档各自冷启动）：亮字像素 9143 → 9674（+5.8%）、亮墨量 +7.0%、中间调 3365 → 3417
    /// （−1.2%，即不增灰边），0.7 以下曲线饱和（0.55 只再多 0.3 个百分点）。2.0 在 13px
    /// 真机字上把边缘压得过狠、字芯散成点，4x 放大看笔画是断的；0.7 字芯连成笔，
    /// 而落点、换行、度量全不动。
    ///
    /// `ZFLY_TEXT_GAMMA=<数>` 可覆盖（1 = 恒等，用来 A/B 对比）。
    fn applyTextGamma(self: *App) void {
        const th = self.cfg.theme;
        const lum = struct {
            fn f(c: [4]f32) f32 {
                return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2];
            }
        }.f;
        var e: f32 = if (lum(th.ink) >= lum(th.card)) 0.7 else 0.55;

        var buf: [16]u16 = undefined;
        const key = std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_TEXT_GAMMA");
        const n = win32.GetEnvironmentVariableW(key, &buf, buf.len);
        if (n > 0 and n < buf.len) {
            var utf8: [32]u8 = undefined;
            if (std.unicode.utf16LeToUtf8(&utf8, buf[0..n])) |len| {
                if (std.fmt.parseFloat(f32, utf8[0..len])) |v| e = v else |_| {}
            } else |_| {}
        }
        self.text.?.setGamma(e);

        // 产品侧默认走 hinted：1x 字号建字体，让 GDI 网格适配把笔画落到像素格上，
        // 不做 4x 超采样与盒平均 → 小字号不再有一圈被平均出来的灰边。
        // 真机 13px 正文实测（深色主题）：实心 12.77% / 灰边 7.24% / 墨量 3684，
        // 对比 outline 的 11.09% / 19.29% / 4728 —— 同样的墨压在实心核里。
        // 成本也更低：首批 241 次烘焙 GDI 345~463 ms、图集 115 KB、上传 13 次，
        // outline 是 1500 ms、189 KB、25 次。
        // `ZFLY_TEXT_RASTER=outline` 退回旧的 4x 轮廓路线（需要亚像素相位时用），
        // `gdi` 退回更老的 4x + 盒平均。
        // `ct` 是 ClearType 3x1 三通道亚像素（只在后端双源混合可用时生效，否则照旧走默认档）。
        // 可取值：gdi（4x + 盒平均）、outline（4x 未 hinting 轮廓）、hinted（1x 网格适配）、ct（三通道）
        var raster: text_mod.Raster = .hinted;
        const n3 = win32.GetEnvironmentVariableW(@ptrCast(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_TEXT_RASTER")), &buf, buf.len);
        if (n3 > 0 and n3 < buf.len) {
            var utf8: [32]u8 = undefined;
            if (std.unicode.utf16LeToUtf8(&utf8, buf[0..n3])) |len| {
                const v = utf8[0..len];
                if (std.mem.eql(u8, v, "gdi")) {
                    raster = .gdi;
                } else if (std.mem.eql(u8, v, "outline")) {
                    raster = .outline;
                } else if (std.mem.eql(u8, v, "ct")) {
                    // 设备不认双源混合就别烤三通道：烤了也画不出去，只会白占显存
                    raster = if (self.backend != null and self.backend.?.ctSupported()) .ct else .hinted;
                    if (raster == .hinted) {
                        std.debug.print("[text] 后端不支持双源混合，ZFLY_TEXT_RASTER=ct 降级为 hinted\n", .{});
                    }
                } else {
                    raster = .hinted;
                }
            } else |_| {}
        }
        self.text.?.setRaster(raster);

        // 0.22 只对 `.outline` 生效：GDI 路线的 `stem_expand` 走 `setExpand`（也是 0.22），
        // 但那条路要求字体打在 4x 网格上，实测 GDI 侧基本是空转。别把它当 GDI 的字重补偿。
        var ex: f32 = 0.22;
        var buf2: [16]u16 = undefined;
        const n4 = win32.GetEnvironmentVariableW(@ptrCast(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_TEXT_EXPAND")), &buf2, buf2.len);
        if (n4 > 0 and n4 < buf2.len) {
            var utf8: [32]u8 = undefined;
            if (std.unicode.utf16LeToUtf8(&utf8, buf2[0..n4])) |len| {
                if (std.fmt.parseFloat(f32, utf8[0..len])) |v| ex = v else |_| {}
            } else |_| {}
        }
        self.text.?.setExpand(ex);

        // 字干加粗（P2 的钩子）：默认关。真机 A/B 过一版，"抬 alpha"那种写法会更雾，
        // 正确的做法是在 4x 网格上做膨胀，留到 P2。`ZFLY_TEXT_DARKEN=0.06` 可先试。
        var k: f32 = 0.0;
        const n2 = win32.GetEnvironmentVariableW(@ptrCast(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_TEXT_DARKEN")), &buf, buf.len);
        if (n2 > 0 and n2 < buf.len) {
            var utf8: [32]u8 = undefined;
            if (std.unicode.utf16LeToUtf8(&utf8, buf[0..n2])) |len| {
                if (std.fmt.parseFloat(f32, utf8[0..len])) |v| k = v else |_| {}
            } else |_| {}
        }
        self.text.?.setStemDarken(k);
    }

    /// 第二十五批：产品侧真页面（侧栏＋搜索框＋表格＋状态栏）。
    /// 一行框架代码不改，全部用已有控件/语义拼出来 —— 证明的是"框架被产品用"。
    /// 产品页数据源：读一次目录（`ZFLY_PROD_DIR` 可换路径）。走 std.fs，不碰
    /// WIN32_FIND_DATAW 的字段对齐——这套结构在 Zig 里手写错一个 offset 就全乱。
    fn loadProductDir(self: *App) void {
        var ebuf: [300]u16 = undefined;
        const elen = win32.GetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_PROD_DIR"), &ebuf, ebuf.len);
        if (elen > 0) {
            const n = std.unicode.utf16LeToUtf8(&self.ui.prod_dir_buf, ebuf[0..elen]) catch 0;
            if (n > 0) self.ui.prod_dir_path = self.ui.prod_dir_buf[0..n];
        }
        self.ui.prod_total = 0;
        var wbuf: [320]u16 = undefined;
        var it = wfs.Iter.open(self.ui.prod_dir_path, &wbuf) orelse {
            std.debug.print("[prod] 打不开目录 {s}\n", .{self.ui.prod_dir_path});
            return;
        };
        defer it.close();
        while (it.next()) |e| {
            if (self.ui.prod_total >= self.ui.prod_names.len) break;
            const i = self.ui.prod_total;
            const ln = @min(e.name.len, 96);
            @memcpy(self.ui.prod_names[i][0..ln], e.name[0..ln]);
            self.ui.prod_lens[i] = @intCast(ln);
            self.ui.prod_sizes[i] = if (e.is_dir) 0 else e.size;
            self.ui.prod_secs[i] = e.mtime;
            self.ui.prod_isdir[i] = e.is_dir;
            self.ui.prod_total += 1;
        }
        std.debug.print("[prod] {s} -> {d} 条\n", .{ self.ui.prod_dir_path, self.ui.prod_total });
    }

    fn prodScrollbar(self: *App) widgets.Scrollbar {
        return .{
            .track_h = self.ui.prod_sb_track_rect[3],
            .view = self.ui.prod_sb_view,
            .content = self.ui.prod_sb_content,
            .offset = self.ui.prod_vscroll,
        };
    }

    fn buildProductPage(self: *App, sc: *scene.Scene, s: f32) !void {
        const th = self.cfg.theme;
        const accent = if (self.accent_swap) th.accent_alt else th.accent;
        const none = [4]f32{ 0, 0, 0, 0 };
        const root = sc.root;

        const shell = try sc.box(root, .{
            .axis = .row,
            .grow = 1,
            .cross_align = .stretch,
            .pad = .{ 12 * s, 10 * s, 12 * s, 10 * s },
            .gap = 12 * s,
        }, th.card, 0);

        // ---- 侧栏：导航行（Tab 可达、读屏报列表项、回车切换）----
        const nav = [_][]const u8{ "媒体库", "正在播放", "稍后再看", "收藏", "历史", "设置" };
        const side = try sc.box(shell, .{
            .axis = .column,
            .width = 190 * s,
            .gap = 4 * s,
            .pad = .{ 6 * s, 6 * s, 6 * s, 6 * s },
        }, elevate(th.card, -0.02), 10 * s);
        _ = try sc.label(side, .{ .height = 18 * s }, "我的", 11 * s, th.ink_dim, 600, false);
        for (nav, 0..) |t, i| {
            const on = self.ui.prod_tab == i;
            const r = try sc.box(side, .{
                .axis = .row,
                .height = 34 * s,
                .pad = .{ 10 * s, 0, 10 * s, 0 },
                .cross_align = .center,
            }, if (on) accent else none, 8 * s);
            _ = try sc.label(r, .{ .height = 34 * s }, t, 13 * s, if (on) .{ 1, 1, 1, 1 } else th.ink, if (on) 600 else 400, false);
            r.text = t; // 无障碍名字（label 是子节点，容器自己是空的）
            r.hit_id = prod_nav_base + @as(u32, @intCast(i));
            r.tabbable = true;
            r.role = 0x00000022;
        }

        // ---- 主列：标题 + 搜索框 / 表格 / 状态栏 ----
        const main = try sc.box(shell, .{ .axis = .column, .grow = 1, .cross_align = .stretch, .gap = 10 * s }, none, 0);
        const head = try sc.box(main, .{ .axis = .row, .height = 34 * s, .cross_align = .center, .gap = 10 * s }, none, 0);
        _ = try sc.label(head, .{ .height = 34 * s }, nav[self.ui.prod_tab], 18 * s, th.ink, 600, false);
        _ = try sc.spacer(head, 1);
        _ = try (widgets.TextField{
            .id = sid_edit,
            .editor = &self.editor,
            .placeholder = "搜索文件名（试试 zig）",
            .focused = self.editFocusOwn(),
            .ime = if (self.own_ime) self.pin[0..self.pin_len] else self.ime_comp[0..self.ime_comp_len],
            .width = 260,
        }).draw(sc, head, s);

        // 数据源：真目录（`ZFLY_PROD_DIR` 给路径，默认当前目录）。只读一次。
        if (!self.ui.prod_loaded) {
            self.loadProductDir();
            self.ui.prod_loaded = true;
        }

        // 输入即筛（ASCII 忽略大小写，中文按字节包含）
        const q = self.editor.text();
        var order: [512]u16 = undefined;
        var n: usize = 0;
        for (0..self.ui.prod_total) |i| {
            const nm = self.ui.prod_names[i][0..self.ui.prod_lens[i]];
            if (q.len == 0 or match.ignoreCase(nm, q)) {
                order[n] = @intCast(i);
                n += 1;
            }
        }
        // 排序：点表头切列/切方向（插入排序，n 一般几十~几百，够用）
        if (self.ui.prod_sort) |sv| {
            var i: usize = 1;
            while (i < n) : (i += 1) {
                var j = i;
                while (j > 0) {
                    const a = order[j - 1];
                    const b = order[j];
                    const before = switch (sv.col) {
                        0 => std.mem.order(u8, self.ui.prod_names[b][0..self.ui.prod_lens[b]], self.ui.prod_names[a][0..self.ui.prod_lens[a]]) == .lt,
                        1 => blk: {
                            if (self.ui.prod_isdir[a] != self.ui.prod_isdir[b]) break :blk self.ui.prod_isdir[a];
                            break :blk self.ui.prod_sizes[b] < self.ui.prod_sizes[a];
                        },
                        2 => self.ui.prod_secs[b] < self.ui.prod_secs[a],
                        else => false,
                    };
                    if (!before) break;
                    order[j - 1] = b;
                    order[j] = a;
                    j -= 1;
                }
            }
            if (!sv.asc) std.mem.reverse(u16, order[0..n]);
        }

        // 表体交给虚拟列表：只有可见那十几行真建出来，几万行也只占这些 quad。
        // 行高 34 与表头同高，行 id 直接用 `prod_row_base + 视觉行号`。
        @memcpy(self.ui.prod_order[0..n], order[0..n]);
        self.ui.prod_n = n;
        // 选中跟**文件**走，不跟行号走：排序换了顺序、筛选换了成员之后，
        // 用数据下标把同一个文件的新行号找回来（找不到 = 被筛掉了，先不显示选中，
        // 但 `prod_sel_data` 留着，清掉搜索词它自己会回来）。
        if (self.ui.prod_sel_data != 9999) {
            self.ui.prod_sel = widgets.listnav.indexOf(order[0..n], @intCast(self.ui.prod_sel_data)) orelse 9999;
        }
        if (self.ui.prod_sel >= n) self.ui.prod_sel = 9999;

        const row_h = 34 * s;
        const sum_w = (self.ui.prod_w[0] + self.ui.prod_w[1] + self.ui.prod_w[2]) * s;
        var api = ViewApi{ .host = self, .scene = sc, .scale = s, .client_w = @floatFromInt(self.size[0]), .client_h = @floatFromInt(self.size[1]) };

        const tbl = try sc.box(main, .{ .axis = .column, .width = sum_w + 14 * s, .gap = 2 * s }, none, 0);

        // 表头：三个格子 +（排序时）标题尾巴上的箭头；拖列宽按这段的几何命中
        const hdr = try sc.box(tbl, .{ .axis = .row, .height = 34 * s, .width = sum_w }, elevate(th.card, -0.02), 0);
        self.ui.prod_pending = hdr;
        const titles = [_][]const u8{ "名称", "大小", "修改时间" };
        for (titles, 0..) |t0, i| {
            const arrow: []const u8 = if (self.ui.prod_sort) |sv| blk: {
                if (sv.col == @as(u8, @intCast(i))) break :blk if (sv.asc) " ▲" else " ▼";
                break :blk "";
            } else "";
            const txt = if (arrow.len > 0) try std.fmt.allocPrint(sc.arena, "{s}{s}", .{ t0, arrow }) else t0;
            const cell = try sc.box(hdr, .{
                .axis = .row,
                .width = self.ui.prod_w[i] * s,
                .height = 34 * s,
                .cross_align = .center,
                .main_align = if (i == 1) .end else .start,
                .pad = .{ 10 * s, 0, 10 * s, 0 },
            }, none, 0);
            cell.clips = true;
            cell.hit_id = prod_head_base + @as(u32, @intCast(i));
            _ = try sc.label(cell, .{}, txt, 12 * s, th.ink_dim, 600, false);
        }

        var bout = widgets.vlist.BarOut{};
        const vl = widgets.VirtualList{
            .id_base = prod_row_base,
            .count = n,
            .scroll = self.ui.prod_vscroll,
            .selected = if (self.ui.prod_sel != 9999) self.ui.prod_sel else null,
            .bar_ids = .{ .track = prod_sb_track_id, .thumb = prod_sb_thumb_id },
            .bar_out = &bout,
            .bar_drag = self.ui.prod_sb_drag,
            // 第三十批：表体自己是**一个** Tab 停靠点（行不是），↑↓ 在行间走
            .list_id = prod_list_id,
            .list_label = "文件列表",
            .style = .{
                .row_h = 34,
                .view_h = 34 * @as(f32, @floatFromInt(prod_vis_rows)),
                .radius = 0,
                .radius_row = 0,
                .row_bg_hot = th.row_hover,
                .row_bg_sel = th.focus,
                .bar = .{ .thumb = elevate(th.ink_faint, 0.18) },
            },
        };
        self.ui.prod_vscroll = vl.clamp(s, self.ui.prod_vscroll);
        const RowCtx = struct {
            a: *App,
            s: f32,
            ink: [4]f32,
            dim: [4]f32,
            fn row(c: @This(), sc2: *scene.Scene, node: *scene.Node, i: usize, hot: bool, sel: bool) !void {
                _ = hot;
                const r = c.a.ui.prod_order[i];
                const rh = 34 * c.s;
                const sel_ink = [4]f32{ 0.98, 0.98, 1, 1 };

                const nm = try sc2.box(node, .{
                    .axis = .row,
                    .width = c.a.ui.prod_w[0] * c.s,
                    .height = rh,
                    .cross_align = .center,
                    .pad = .{ 10 * c.s, 0, 10 * c.s, 0 },
                }, .{ 0, 0, 0, 0 }, 0);
                nm.clips = true;
                _ = try sc2.label(nm, .{}, c.a.ui.prod_names[r][0..c.a.ui.prod_lens[r]], 12 * c.s, if (sel) sel_ink else c.ink, 400, false);

                const szb = try sc2.arena.alloc(u8, 24);
                const sz = if (c.a.ui.prod_isdir[r]) "<DIR>" else filesize.fmtSize(szb, c.a.ui.prod_sizes[r]);
                const sc_ = try sc2.box(node, .{
                    .axis = .row,
                    .width = c.a.ui.prod_w[1] * c.s,
                    .height = rh,
                    .cross_align = .center,
                    .main_align = .end,
                    .pad = .{ 0, 0, 10 * c.s, 0 },
                }, .{ 0, 0, 0, 0 }, 0);
                _ = try sc2.label(sc_, .{}, sz, 12 * c.s, if (sel) sel_ink else c.dim, 400, false);

                const timb = try sc2.arena.alloc(u8, 24);
                const tm = filesize.fmtTime(timb, c.a.ui.prod_secs[r]);
                const tmw = try sc2.box(node, .{
                    .axis = .row,
                    .width = c.a.ui.prod_w[2] * c.s,
                    .height = rh,
                    .cross_align = .center,
                    .pad = .{ 10 * c.s, 0, 0, 0 },
                }, .{ 0, 0, 0, 0 }, 0);
                tmw.clips = true;
                _ = try sc2.label(tmw, .{}, tm, 11 * c.s, if (sel) sel_ink else c.dim, 400, false);
            }
        };
        const rc = RowCtx{ .a = self, .s = s, .ink = th.ink, .dim = th.ink_dim };
        _ = try vl.draw(sc, tbl, &api, s, rc, RowCtx.row);

        // solve 之后读滚动条的两个节点：拖拽/点轨道要用它的几何
        self.ui.prod_sb_pending = bout.rail;
        self.ui.prod_sb_view = bout.view_h;
        self.ui.prod_sb_content = bout.view_h + bout.max_scroll;

        // 从像素偏移反推行号（状态栏的起-止、双击都按视觉行号走）
        var off: usize = 0;
        if (row_h > 0) off = @intFromFloat(@max(0, @floor(self.ui.prod_vscroll / row_h)));
        if (off > n) off = n;
        self.ui.prod_off = off;
        self.ui.prod_shown = @min(n - off, prod_vis_rows);

        // 状态栏：筛选词 / 行数 / 排序（挤到底部，中间留空）
        _ = try sc.spacer(main, 1);
        var stbuf: [128]u8 = undefined;
        const sort_txt: []const u8 = if (self.ui.prod_sort) |sv| switch (sv.col) {
            0 => if (sv.asc) "名称 ▲" else "名称 ▼",
            1 => if (sv.asc) "大小 ▲" else "大小 ▼",
            else => if (sv.asc) "时间 ▲" else "时间 ▼",
        } else "默认";
        const shown = self.ui.prod_shown;
        const shown_lo: usize = if (n == 0) 0 else off + 1;
        const shown_hi: usize = off + shown;
        const status = if (self.ui.prod_open_len > 0)
            std.fmt.bufPrint(&stbuf, "{s} · {d}-{d}/{d} · 排序 {s} · 已打开《{s}》", .{ self.ui.prod_dir_path, shown_lo, shown_hi, n, sort_txt, self.ui.prod_open_label[0..self.ui.prod_open_len] }) catch "状态"
        else
            std.fmt.bufPrint(&stbuf, "{s} · {d}-{d}/{d} · 排序 {s}", .{ self.ui.prod_dir_path, shown_lo, shown_hi, n, sort_txt }) catch "状态";
        _ = try sc.label(main, .{ .height = 20 * s }, status, 11 * s, th.ink_dim, 400, false);
    }

    fn textBlock(self: *App, sc: *scene.Scene, page: *scene.Node, s: f32, hdr: []const u8, body: []const u8, alt: ?usize, col: [4]f32) !void {
        const th = self.cfg.theme;
        const sec = try sc.box(page, .{
            .axis = .column,
            .gap = 8 * s,
            .pad = .{ 14 * s, 12 * s, 14 * s, 12 * s },
        }, .{ 0, 0, 0, 0 }, 0);
        _ = try sc.label(sec, .{ .height = 20 * s }, hdr, 12 * s, th.ink_dim, 600, false);
        const b = try sc.label(sec, .{ .width = 760 * s }, body, 13 * s, col, 400, true);
        if (alt) |ai| {
            if (self.tv[ai]) |*t| {
                b.text_alt = t;
                // 量高也得走同一个实例（advance 相同，量出来的高度一样，但口径要一致）
                b.box.ctx = @ptrCast(t);
            }
        }
    }

    fn separator(self: *App, sc: *scene.Scene, page: *scene.Node, s: f32) !void {
        _ = self;
        _ = try sc.box(page, .{ .height = @max(1, s) }, .{ 1, 1, 1, 0.06 }, 0);
    }

    /// 调试用：ZFLY_SCALE 强制首帧缩放系数（0.5–4.0），用来模拟不同 DPI 档位。
    /// 只在启动时读一次；WM_DPICHANGED 仍以系统值为准。
    fn envScaleOverride() ?f32 {
        var buf: [16]u16 = undefined;
        const key = std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_SCALE");
        const n = win32.GetEnvironmentVariableW(key, &buf, buf.len);
        if (n == 0 or n >= buf.len) return null;
        var utf8: [32]u8 = undefined;
        const len = std.unicode.utf16LeToUtf8(&utf8, buf[0..n]) catch return null;
        const v = std.fmt.parseFloat(f32, utf8[0..len]) catch return null;
        if (v < 0.5 or v > 4.0) return null;
        return v;
    }

    /// F5：重读 zfly.ini，换掉整份配置后整屏重绘。    /// 只对"每帧现取"的字段有用（间距、配色、字号、卡片宽、封面尺寸）；
    /// 窗口尺寸、图集大小这类建解构时定死的东西，要重启才生效。
    fn reloadCfg(self: *App) void {
        const io = self.io orelse {
            std.debug.print("[cfg] 没有 io 实例，无法热重读\n", .{});
            return;
        };
        self.cfg = theme.load(io, std.heap.page_allocator);
        // 记下这次读到的指纹：否则自己这次重读会被轮询当成"又变了"，无限循环
        self.cfg_stamp = self.cfgIniStamp();
        self.force_full = true;
        self.needs_frame = true;
        std.debug.print("[cfg] 热重读完成（窗口尺寸类改动需重启）\n", .{});
    }

    /// zfly.ini 的指纹：mtime（纳秒）+ 字节数。文件不存在 → {0, -1}。
    /// 只 stat 不读内容，代价是十几微秒；内容变了才真正 load。
    /// 当前该盯哪个 ini 名字（日志用），与 cfgIniStamp 同一口径，避免日志指错文件。
    fn activeIniName(self: *App) []const u8 {
        const io = self.io orelse return theme.ini_name;
        const st = theme.statActiveIni(io, self.backing);
        return if (st.name.len > 0) st.name else theme.ini_name;
    }

    fn cfgIniStamp(self: *App) [2]i128 {
        const io = self.io orelse return .{ 0, -1 };
        // 盯真正会被读的那份：程序目录优先 → 工作目录，新名优先 → 旧名回落。
        // 只看工作目录的话，发布形态（ini 在 exe 旁边）热重载是空转的，日志却报"已开"。
        const st = theme.statActiveIni(io, self.backing);
        if (st.size < 0) return .{ 0, -1 };
        return .{ st.mtime_ns, @intCast(st.size) };
    }

    /// 把当前窗口矩形写回 ini。最大化 / 最小化时不存（下次按默认还原），
    /// 拖动结束（WM_EXITSIZEMOVE）和退出（WM_DESTROY）各调一次。
    fn savePlacement(self: *App) void {
        if (win32.IsZoomed(self.win.hwnd) != 0) return;
        var r: win32.RECT = undefined;
        _ = win32.GetWindowRect(self.win.hwnd, &r);
        const w = r.right - r.left;
        const h = r.bottom - r.top;
        if (w < 200 or h < 160) return;
        theme.writePlacement(self.backing, r.left, r.top, w, h);
    }

    /// 轮询一次：指纹变了就重读。写文件的人可能只写了一半（mtime 已变、size 还没到），
    /// 所以下一次轮询还会再比一次——load 失败会静默退回默认，不会崩。
    fn pollCfg(self: *App) void {
        const now = self.cfgIniStamp();
        if (now[0] == self.cfg_stamp[0] and now[1] == self.cfg_stamp[1]) return;
        std.debug.print("[cfg] 检测到 {s} 变更（{d} B），自动热重载\n", .{ self.activeIniName(), now[1] });
        self.reloadCfg();
    }
    /// 编码格式由库内定（R8G8B8A8_UNORM_SRGB + CPU 生成 mip），调用方只管给像素。
    pub fn createTexture(self: *App, w: u32, h: u32, rgba: []const u8) !backend_mod.TexId {
        const b = if (self.backend) |*x| x else return error.NoBackend;
        return b.createTextureRGBA8(w, h, rgba);
    }

    /// 释放纹理。真正回收延后 2 帧：三缓冲下本帧刚提交的 batch 可能还在 GPU 队列里。
    pub fn releaseTexture(self: *App, id: backend_mod.TexId) void {
        if (self.backend) |*b| b.releaseTexture(id);
    }

    /// 外部纹理的 mip 链上限（1..8，含 level0）。缩略图页面（卡片 150px 宽、原图 1382px）
    /// 采样只落到前 3 级，设 4 能省掉后面四级的 CPU 缩图与约 1.3 MB/张 显存，画质不变。
    /// 默认 8（不改变既有行为），想收窄的产品在自己初始化时调一次。
    pub fn setTexMipCap(self: *App, n: u32) void {
        if (self.backend) |*b| b.tex_mip_cap = @max(1, @min(n, 8));
    }

    /// 外部纹理池的运行时上限（1..256），默认 128（= 两屏卡片墙）。
    /// 只在 init 前调没有意义；init 之后随时可调，缩小不会抢走在用的槽。
    pub fn setImageLimit(self: *App, n: u16) void {
        if (self.backend) |*b| b.setImageLimit(n);
    }

    /// 纹理池状态：limit / used / pending_free / free_ready。
    /// 卡片墙这类场景先用 free_ready 判断还要不要继续提交解码结果，
    /// 而不是等 createTexture 报 TexturePoolFull 再回滚。
    pub fn texturePool(self: *App) ?backend_mod.Backend.PoolStat {
        if (self.backend) |*b| return b.texturePool();
        return null;
    }

    /// `ZFLY_DEMO_TEXBENCH=1`：同一张 1920×1080 图，量"原尺寸上传"和
    /// "先缩到 300×168 再上传"的真实耗时，再打一行池状态。
    /// 这就是"上传慢的真正原因是 CPU 逐级 mip，不是缺 staging"的现场证据。
    fn texBench(self: *App) void {
        const b = if (self.backend) |*x| x else return;
        const sw: usize = 1920;
        const sh: usize = 1080;
        const px = std.heap.page_allocator.alloc(u8, sw * sh * 4) catch return;
        defer std.heap.page_allocator.free(px);
        for (px, 0..) |*p, i| p.* = @truncate((i *% 37) ^ (i >> 9));
        var small = decode.scaleRGBA8(px, 1920, 1080, 300, 168) catch return;
        defer small.deinit();

        // 各自先跑一次热身（首张要走驱动侧资源创建），再各跑 3 次取平均
        const full_ns = self.benchUpload(b, sw, sh, px, 3);
        const small_ns = self.benchUpload(b, small.width, small.height, small.pixels, 3);
        const scale_ns = App.benchScale(px, 1920, 1080, 300, 168, 3);

        const st = b.texturePool();
        std.debug.print("[texbench] 原尺寸 {d}x{d}（{d} KB）上传 {d:.2} ms；缩到 {d}x{d}（{d} KB）上传 {d:.2} ms（缩图本身 {d:.2} ms，省下 {d:.0}% 上传时间）；池 limit={d} used={d} pending_free={d} free_ready={d}\n", .{
            sw,                                                  sh,
            (sw * sh * 4) / 1024,                                nsToMs(full_ns),
            small.width,                                         small.height,
            (@as(usize, small.width) * small.height * 4) / 1024, nsToMs(small_ns),
            nsToMs(scale_ns),                                    if (full_ns == 0) @as(f64, 0) else 100.0 * (1.0 - @as(f64, @floatFromInt(small_ns)) / @as(f64, @floatFromInt(full_ns))),
            st.limit,                                            st.used,
            st.pending_free,                                     st.free_ready,
        });
    }

    /// 图片管线真机测试用的假取图器：要么回一张 8×8 PNG，要么现场造 1024×768 RGBA。
    const PipeBenchCtx = struct {
        hits: u32 = 0,
        mode: PipeBenchMode = .png,
    };

    fn pipeBenchFetch(ctx: ?*anyopaque, alloc: std.mem.Allocator, key: []const u8) anyerror![]u8 {
        _ = key;
        const c: *PipeBenchCtx = @ptrCast(@alignCast(ctx.?));
        c.hits += 1;
        switch (c.mode) {
            .png => return alloc.dupe(u8, @embedFile("image/testdata/quad.png")),
            .raw => {
                const px = try alloc.alloc(u8, 1024 * 768 * 4);
                for (px, 0..) |*q, i| q.* = @truncate((i *% 37) ^ (i >> 9));
                return px;
            },
        }
    }

    /// 图片管线的真机数字（`ZFLY_DEMO_PIPEBENCH=1`）。
    ///
    /// 两件事分开量，不要把结论混在一起：
    /// - 去重：同 key 提交两遍，`fetch` 只应增长一次；
    /// - 主线程延迟：`poll` 单次最长耗时（这是唯一会影响帧率的东西）。
    /// 线程数扫 1/2/4：本机是 2 核 A4-5300，超过核数就能看出"是锁在拖，
    /// 还是有线程把主线程的核抢走了"。
    fn pipeBench(self: *App) void {
        _ = self;
        for ([_]u8{ 1, 2, 4 }) |tn| {
            const r = App.pipeBenchOnce(tn, .png, 128, true) orelse continue;
            std.debug.print("[pipebench] A 去重+解码 threads={d}：提交 256 次 / 128 个 key → 取图 {d} 次、交出 {d} 份 Done（坏 {d} 份）；总 {d:.2} ms / {d} 次 poll，单次 poll 最长 {d:.1} µs\n", .{
                tn, r.fetch, r.done, r.bad, nsToMs(r.wall_ns), r.polls, @as(f64, @floatFromInt(r.max_poll_ns)) / 1000.0,
            });
        }
        // 建议值（核数）单独跑一遍：这是该拿去用的配置
        {
            const tn = imagePipe.suggestedThreads();
            const r = App.pipeBenchOnce(tn, .png, 128, true) orelse return;
            std.debug.print("[pipebench] A' 建议配置 threads={d}（核数）：取图 {d} 次、交出 {d} 份 Done（坏 {d} 份）；总 {d:.2} ms，单次 poll 最长 {d:.1} µs\n", .{
                tn, r.fetch, r.done, r.bad, nsToMs(r.wall_ns), @as(f64, @floatFromInt(r.max_poll_ns)) / 1000.0,
            });
        }
        for ([_]u8{ 1, 2 }) |tn| {
            const r = App.pipeBenchOnce(tn, .raw, 16, false) orelse continue;
            std.debug.print("[pipebench] B 原始字节 threads={d}：{d} 张 1024×768 RGBA（每张 3072 KB）由取图线程现场生成 → 交出 {d} 份（坏 {d} 份）；总 {d:.2} ms / {d} 次 poll，单次 poll 最长 {d:.1} µs\n", .{
                tn, 16, r.done, r.bad, nsToMs(r.wall_ns), r.polls, @as(f64, @floatFromInt(r.max_poll_ns)) / 1000.0,
            });
        }
    }

    const PipeBenchMode = enum { png, raw };

    const PipeBenchResult = struct {
        fetch: u32 = 0,
        done: usize = 0,
        bad: usize = 0,
        polls: usize = 0,
        wall_ns: u64 = 0,
        max_poll_ns: u64 = 0,
    };

    /// 跑一轮：`keys` 个 key（`twice` = 每个提交两遍，验合并），主线程每次只要 2 张。
    fn pipeBenchOnce(threads: u8, mode: PipeBenchMode, keys: usize, twice: bool) ?PipeBenchResult {
        var p: imagePipe.Pipe = undefined;
        p.init(std.heap.page_allocator, threads) catch return null;
        defer p.deinit();
        var ctx = PipeBenchCtx{ .mode = mode };
        p.setFetcher(&ctx, pipeBenchFetch);

        var out: [2]imagePipe.Done = undefined;
        const t0 = qpcNs();
        var i: usize = 0;
        while (i < keys) : (i += 1) {
            var buf: [32]u8 = undefined;
            const k = std.fmt.bufPrint(&buf, "{s}/{d}", .{ @tagName(mode), i }) catch continue;
            const o = imagePipe.Options{
                .key = k,
                .max_w = if (mode == .png) 4 else 0,
                .max_h = if (mode == .png) 4 else 0,
                .decode = mode == .png,
            };
            _ = p.request(o) catch {};
            if (twice) _ = p.request(o) catch {};
        }

        var r = PipeBenchResult{};
        // 判据是"表里在册条目归零"：按收到几个 Done 判会提前退出（同 key 有两个等待者）。
        while (true) {
            const p0 = qpcNs();
            const n = p.poll(&out);
            const d = qpcNs() - p0;
            r.polls += 1;
            if (d > r.max_poll_ns) r.max_poll_ns = d;
            for (out[0..n]) |done| {
                r.done += 1;
                switch (done.value()) {
                    .pixels => |px| {
                        if (mode != .png or px.width != 4 or px.height != 4) r.bad += 1;
                    },
                    .bytes => |b| {
                        if (mode != .raw or b.len != 1024 * 768 * 4) r.bad += 1;
                    },
                    .failed => r.bad += 1,
                }
                done.deinit();
            }
            if (p.stat().entries == 0) break;
            // 产品是每帧 poll 一次；这里也别忙等，否则主线程会把取图线程的核抢走，
            // 量出来的"总耗时"就变成我自己饿死自己的结果。
            if (n == 0) Sleep(1);
        }
        r.fetch = ctx.hits;
        r.wall_ns = qpcNs() - t0;
        return r;
    }

    fn benchUpload(self: *App, b: *Backend, w: u32, h: u32, px: []const u8, times: u32) u64 {
        _ = self;
        // 热身：首次上传含驱动侧惰性初始化，算进去会失真
        if (b.createTextureRGBA8(w, h, px)) |id| b.releaseTexture(id) else |_| {}
        var total: u64 = 0;
        var i: u32 = 0;
        while (i < times) : (i += 1) {
            const t0 = qpcNs();
            if (b.createTextureRGBA8(w, h, px)) |id| b.releaseTexture(id) else |_| {}
            total += qpcNs() - t0;
        }
        return total / times;
    }

    fn benchScale(px: []const u8, w: u32, h: u32, mw: u32, mh: u32, times: u32) u64 {
        var total: u64 = 0;
        var i: u32 = 0;
        while (i < times) : (i += 1) {
            const t0 = qpcNs();
            var d = decode.scaleRGBA8(px, w, h, mw, mh) catch return 0;
            total += qpcNs() - t0;
            d.deinit();
        }
        return total / times;
    }

    /// 装上注入点。传 `.{ .ctx = ..., .build = ..., .overlay = ... }`。
    /// 装完立刻要一帧，否则消费方挂上去的东西要等到下一次鼠标动才出现。
    pub fn setViewHook(self: *App, hook: ViewHook) void {
        self.view_hook = hook;
        self.needs_frame = true;
    }

    /// 消费方从别的线程/回调里要求重绘（比如后台解码回来了）。
    /// 只置一个标志，真正的帧在下一次消息循环里出；不跨线程碰 D3D11。
    pub fn requestFrame(self: *App) void {
        self.needs_frame = true;
    }

    /// 装上外部渲染源的帧前置钩子（libmpv 用这个）。传 null 解掉。
    /// 回调在渲染线程上跑，每帧一次；**别在里面做重活**，就是"把已有的一帧画进纹理"。
    pub fn setPreFrame(self: *App, hook: ?FrameHook) void {
        self.pre_frame = hook;
        self.needs_frame = true;
    }

    /// 给外挂渲染源用：拿到框架的 D3D11 后端（建纹理、拿设备都靠它）。
    /// 没建成后端（无窗口/初始化失败）时返回 null。
    pub fn backendPtr(self: *App) ?*backend_mod.Backend {
        if (self.backend) |*b| return b;
        return null;
    }

    /// 给外挂渲染源用：窗口句柄（mpv 出帧时 PostMessage 唤醒消息泵）。
    pub fn hwndPtr(self: *App) win32.HWND {
        return self.win.hwnd;
    }

    /// 换成自己的窗口图标（`.ico` 文件）。
    ///
    /// 文件不存在 / 不是图标 → 退回系统默认「应用」图标，不会把任务栏变回白纸。
    /// 图标是运行时从文件加载的，不需要资源脚本（`.rc`），消费方也不必改构建链。
    pub fn setWindowIconPath(self: *App, path: []const u8) void {
        const fresh = icon.fromIcoFile(path) orelse blk: {
            std.debug.print("[icon] 读不到 {s}，退回系统默认图标\n", .{path});
            break :blk icon.systemDefault() orelse return;
        };
        icon.apply(self.win.hwnd, fresh);
        self.hicon.destroy();
        self.hicon = fresh;
        self.needs_frame = true;
    }

    /// 单实例：抢到返回 true。
    ///
    /// 已经有一个同名实例在跑时，把它的窗口提到前台并返回 **false** —— 调用方拿到
    /// false 就该立刻 `destroy` 并返回，不要再建第二套窗口和交换链。
    /// 名字建议带产品前缀（如 "myapp-main"）；框架会自己加 `Local\` 前缀。
    pub fn claimSingleInstance(self: *App, name: []const u8) bool {
        // 已经声明过就不算冲突：重复调用是无害的
        if (self.inst_mutex != null) return true;
        const c = single.claim(name) orelse {
            std.debug.print("[single] 互斥体建不出来，按「没冲突」继续跑\n", .{});
            return true;
        };
        self.inst_mutex = c.handle;
        if (!c.already) return true;
        const ok = single.activate("ZflyMain");
        std.debug.print("[single] 已有实例（{s}），本进程退出；提到前台={}\n", .{ name, ok });
        return false;
    }

    /// 挂一个通知区（托盘）图标。
    ///
    /// `opts.items` 非空时自动配一个右键菜单，选中项以 `Event.tray.command` 报上来；
    /// 菜单由框架用系统 `TrackPopupMenu` 弹（托盘图标活在 Explorer 里，自绘菜单没有可靠落点）。
    ///
    /// 返回 false 基本只有两种情况：Explorer 还没起好、图标数量到上限。稍后可以再调一次。
    /// Explorer 重启会清空所有图标，框架自己认 `TaskbarCreated` 并重新挂上，产品不用管。
    ///
    /// ⚠ 图标属于系统而不是窗口：进程退出前必须 `removeTray()`（`destroy` 里已经代做），
    /// 否则会留一个死图标，直到鼠标划过它才消失。
    pub fn addTray(self: *App, opts: TrayOpts) bool {
        self.removeTray(); // 重复调用 = 重新挂，不叠图标

        const id = opts.id;
        var d = tray.Data.init(self.win.hwnd, id, tray.callbackMessage(id));
        d.setTip(if (opts.tip.len > 0) opts.tip else "zfly");

        // 图标：给了路径就自己加载一份（托盘小图标，任务栏尺寸）；否则借窗口那档
        if (opts.icon_path.len > 0) {
            if (icon.fromIcoFile(opts.icon_path)) |set| {
                self.tray_icon = set;
                d.setIcon(set.small orelse set.big);
            } else {
                std.debug.print("[tray] 读不到图标 {s}，用窗口图标\n", .{opts.icon_path});
                d.setIcon(self.hicon.small orelse self.hicon.big);
            }
        } else {
            d.setIcon(self.hicon.small orelse self.hicon.big);
        }

        // 菜单项拷一份：调用方给的切片可能活在一帧的 arena 里
        if (!self.copyTrayItems(opts.items)) {
            std.debug.print("[tray] 菜单项拷贝失败（共 {d} 项），只挂图标\n", .{opts.items.len});
        }

        if (!tray.add(&d)) {
            std.debug.print("[tray] Shell_NotifyIcon(NIM_ADD) 失败：Explorer 可能没起好\n", .{});
            self.tray_icon.destroy();
            self.tray_icon = .{};
            return false;
        }
        // 第 4 版协议：事件码/坐标拆分语义更清楚，Win10/11 上一直是它
        _ = tray.setVersion(&d, tray.NOTIFYICON_VERSION_4);
        self.tray_data = d;
        std.debug.print("[tray] 已挂上 id={d} 菜单={d} 项 回调消息=0x{X}\n", .{ id, self.tray_items.len, d.cb_msg });
        return true;
    }

    /// 换托盘提示文字（鼠标悬停显示的那行）。
    pub fn setTrayTip(self: *App, tip: []const u8) bool {
        const d = if (self.tray_data) |*p| p else return false;
        d.setTip(tip);
        return tray.modify(d);
    }

    /// 弹一条气泡通知。`flags` 用 `tray.NIIF_INFO` / `NIIF_WARNING` / `NIIF_ERROR`。
    pub fn trayBalloon(self: *App, title: []const u8, text: []const u8, flags: u32) bool {
        const d = if (self.tray_data) |*p| p else return false;
        return tray.balloon(d, title, text, flags);
    }

    /// 摘掉托盘图标（进程退出前必须做，重复调用无害）。
    pub fn removeTray(self: *App) void {
        if (self.tray_data) |*d| {
            const ok = tray.remove(d);
            std.debug.print("[tray] 已摘掉（{}）\n", .{ok});
            self.tray_data = null;
        }
        if (self.tray_items.len > 0) {
            for (self.tray_items) |it| self.backing.free(it.label);
            self.backing.free(self.tray_items);
            self.tray_items = &.{};
        }
        self.tray_icon.destroy();
        self.tray_icon = .{};
    }

    fn copyTrayItems(self: *App, items: []const tray.Item) bool {
        if (items.len == 0) return true;
        const arr = self.backing.alloc(tray.Item, items.len) catch return false;
        var done: usize = 0;
        for (items, 0..) |it, i| {
            arr[i] = it;
            arr[i].label = self.backing.dupe(u8, it.label) catch {
                // 半途失败：已经拷的也要还回去，否则泄漏
                for (arr[0..done]) |q| self.backing.free(q.label);
                self.backing.free(arr);
                return false;
            };
            done += 1;
        }
        self.tray_items = arr;
        return true;
    }

    /// `TaskbarCreated`：Explorer 重启后所有托盘图标都没了，按原样再挂一次。
    ///
    /// 真实的"Explorer 重启"里图标已经不在了，`NIM_ADD` 成功；但如果图标其实还在
    /// （有人手动广播这条消息、或 Explorer 又把它恢复了），`NIM_ADD` 会失败，
    /// 这时退到 `NIM_MODIFY`——它同样是"把图标和提示重新注册一遍"，效果一样。
    fn readdTray(self: *App) void {
        const keep = if (self.tray_data) |d| d else return;
        var d = keep;
        if (tray.add(&d)) {
            _ = tray.setVersion(&d, tray.NOTIFYICON_VERSION_4);
            self.tray_data = d;
            std.debug.print("[tray] Explorer 重启，图标已重挂 id={d}\n", .{d.id});
            return;
        }
        if (tray.modify(&d)) {
            self.tray_data = d;
            std.debug.print("[tray] Explorer 重启，图标本来就在（NIM_MODIFY 刷回来）id={d}\n", .{d.id});
            return;
        }
        std.debug.print("[tray] Explorer 重启后重挂失败\n", .{});
    }

    /// 托盘回调（第 4 版协议）。
    fn onTrayMessage(self: *App, w_param: win32.WPARAM, l_param: win32.LPARAM) void {
        const h = tray.decode(w_param, l_param);
        // 只认自己的图标 id：多个图标时消息号不同，但保险起见再比一次
        if (self.tray_data) |d| {
            if (h.id != d.id) return;
        } else return;

        switch (h.event) {
            tray.NIN_SELECT, tray.NIN_KEYSELECT => {
                std.debug.print("[tray] 左键\n", .{});
                // 默认动作：把窗口提回来。外部认领（返回 true）就不做
                if (!self.hookEvent(.{ .tray = .{ .click = {} } })) {
                    _ = win32.ShowWindow(self.win.hwnd, 9); // SW_RESTORE
                    _ = win32.SetForegroundWindow(self.win.hwnd);
                }
            },
            tray.WM_CONTEXTMENU => {
                if (self.tray_items.len == 0) return;
                const menu = tray.buildMenu(self.tray_items) orelse return;
                defer tray.destroyMenu(menu);
                const cmd = tray.trackMenu(menu, self.win.hwnd, h.x, h.y);
                if (cmd != 0) {
                    std.debug.print("[tray] 菜单 → cmd={d}\n", .{cmd});
                    _ = self.hookEvent(.{ .tray = .{ .command = cmd } });
                } else {
                    _ = self.hookEvent(.{ .tray = .{ .menu_closed = {} } });
                }
            },
            tray.NIN_BALLOONUSERCLICK => {
                _ = self.hookEvent(.{ .tray = .{ .balloon_click = {} } });
            },
            else => {},
        }
    }

    /// 任务栏按钮上显示进度条（`done / total`）。`total = 0` 表示"不定进度"（滚动条）。
    ///
    /// 任务栏按钮属于 Explorer，产品没有句柄，这里走 COM 的 `ITaskbarList3`。
    /// 接口第一次用才创建；系统不支持（`ok()` 为假）时静默返回 0，产品不用判平台。
    pub fn setTaskbarProgress(self: *App, done: u64, total: u64) void {
        self.ensureTaskbar();
        if (!self.taskbar.ok()) return;
        const hr = if (total == 0)
            self.taskbar.setProgress(self.win.hwnd, 0, 0)
        else
            self.taskbar.setProgress(self.win.hwnd, done, total);
        std.debug.print("[taskbar] 进度 {d}/{d} hr=0x{X}\n", .{ done, total, @as(u32, @bitCast(hr)) });
    }

    /// 进度条配色/状态：`taskbar_mod.ProgressState` 里的 `normal` / `error_red` / `paused` / `indeterminate` / `none`。
    pub fn setTaskbarProgressState(self: *App, state: u32) void {
        self.ensureTaskbar();
        if (!self.taskbar.ok()) return;
        const hr = self.taskbar.setState(self.win.hwnd, state);
        std.debug.print("[taskbar] 状态 0x{X} hr=0x{X}\n", .{ state, @as(u32, @bitCast(hr)) });
    }

    /// 清掉任务栏进度条（等价于把状态设成 `none`）。
    pub fn clearTaskbarProgress(self: *App) void {
        self.setTaskbarProgressState(taskbar_mod.ProgressState.none);
    }

    /// 在任务栏按钮右下角贴一个角标图标（未读数、录音中等）。传 `.ico` 路径，空串 = 清除。
    /// 图标由框架加载并持有，`clearTaskbarOverlay` 或 `destroy` 时释放。
    pub fn setTaskbarOverlay(self: *App, ico_path: []const u8, desc: []const u8) bool {
        self.ensureTaskbar();
        if (!self.taskbar.ok()) return false;
        self.clearTaskbarOverlay();
        if (ico_path.len == 0) return true;
        const set = icon.fromIcoFile(ico_path) orelse {
            std.debug.print("[taskbar] 读不到角标图标 {s}\n", .{ico_path});
            return false;
        };
        self.taskbar_overlay = set;
        const hr = self.taskbar.setOverlay(self.win.hwnd, set.small orelse set.big, null);
        std.debug.print("[taskbar] 角标 {s} hr=0x{X}\n", .{ desc, @as(u32, @bitCast(hr)) });
        return hr == 0;
    }

    pub fn clearTaskbarOverlay(self: *App) void {
        if (self.taskbar_overlay.small == null and self.taskbar_overlay.big == null) return;
        if (self.taskbar.ok()) _ = self.taskbar.setOverlay(self.win.hwnd, null, null);
        self.taskbar_overlay.destroy();
        self.taskbar_overlay = .{};
    }

    /// 任务栏缩略图上的按钮（Win7+，最多 7 个）。图标用 `LoadIconW` 或 `icon` 拿到的 `HICON`，
    /// 提示串用 `taskbar_mod.setTip` 写（它会顺手打开 `THB_TOOLTIP`）。
    /// 点击不走 `Event.click`：系统发的是 `WM_COMMAND`，框架转成 `Event.thumb_click`（值是 `i_id`）。
    /// 返回 true = 系统收下了这一排按钮。
    pub fn setThumbButtons(self: *App, items: []const taskbar_mod.ThumbButton) bool {
        self.ensureTaskbar();
        if (!self.taskbar.ok()) return false;
        const hr = self.taskbar.addButtons(self.win.hwnd, items);
        std.debug.print("[taskbar] 缩略图按钮 {d} 个 hr=0x{X}\n", .{ items.len, @as(u32, @bitCast(hr)) });
        return hr == 0;
    }

    /// 只改状态/图标/提示（按 `i_id` 对应），不重建整排。
    pub fn updateThumbButtons(self: *App, items: []const taskbar_mod.ThumbButton) bool {
        if (!self.taskbar.ok()) return false;
        const hr = self.taskbar.updateButtons(self.win.hwnd, items);
        return hr == 0;
    }

    fn ensureTaskbar(self: *App) void {
        if (self.taskbar.p == null) self.taskbar = taskbar_mod.Taskbar.init();
    }

    /// 登记一个全局热键（任何前台程序下都命中）。`mods` 用 `zfly.hotkey.MOD_*`，
    /// `vk` 是虚拟键码（`'A'..'Z'`、`0x70..0x7B` = F1..F12）。
    ///
    /// 返回 false 基本都是"这个组合已被别的程序占用"——系统不允许两个程序抢同一个。
    /// 命中后以 `Event.hotkey`（带 id）报上来；进程退出时框架统一注销。
    pub fn registerHotkey(self: *App, id: u32, mods: u32, vk: u32) bool {
        if (id == 0) {
            std.debug.print("[hotkey] id 不能为 0（0 是保留值）\n", .{});
            return false;
        }
        // 同一个 id 重复登记：先注销，避免"第二次失败但第一次还生效"的错觉
        _ = self.unregisterHotkey(id);
        const mods_eff = mods | hotkey_mod.MOD_NOREPEAT;
        if (!hotkey_mod.register(self.win.hwnd, id, mods_eff, vk)) {
            var buf: [64]u8 = undefined;
            std.debug.print("[hotkey] 登记失败：{s}（多半被别的程序占了）\n", .{hotkey_mod.describe(&buf, mods_eff, vk)});
            return false;
        }
        if (self.hotkey_n < self.hotkeys.len) {
            self.hotkeys[self.hotkey_n] = id;
            self.hotkey_n += 1;
        }
        var buf: [64]u8 = undefined;
        std.debug.print("[hotkey] 已登记 id={d} {s}\n", .{ id, hotkey_mod.describe(&buf, mods_eff, vk) });
        return true;
    }

    pub fn unregisterHotkey(self: *App, id: u32) bool {
        var found = false;
        var i: usize = 0;
        while (i < self.hotkey_n) : (i += 1) {
            if (self.hotkeys[i] == id) {
                found = true;
                var j = i;
                while (j + 1 < self.hotkey_n) : (j += 1) self.hotkeys[j] = self.hotkeys[j + 1];
                self.hotkey_n -= 1;
                break;
            }
        }
        if (!found) return false;
        return hotkey_mod.unregister(self.win.hwnd, id);
    }

    /// 窗口当前所在那块屏的工作区（像素）。摆浮层、弹原生对话框、算"最多能多宽"时用它，
    /// 别用主屏——多显示器下主屏和窗口所在的屏经常不是同一块。
    pub fn workArea(self: *App) win32.RECT {
        return win32.workAreaFor(self.win.hwnd);
    }

    /// 把窗口移动到目标屏并居中（比如"在另一块屏打开"）。
    pub fn centerOnMonitorAt(self: *App, x: i32, y: i32) void {
        const wa = win32.workAreaAt(x, y);
        const wa_w = wa.right - wa.left;
        const wa_h = wa.bottom - wa.top;
        const w: i32 = @intCast(self.size[0] / @as(u32, @intFromFloat(self.scale)));
        const h: i32 = @intCast(self.size[1] / @as(u32, @intFromFloat(self.scale)));
        const nx = wa.left + @divTrunc(@max(0, wa_w - w), 2);
        const ny = wa.top + @divTrunc(@max(0, wa_h - h), 2);
        self.win.moveResize(nx, ny, w, h);
        self.needs_frame = true;
        self.force_full = true;
    }

    /// 换成框架预设的暗/浅色板（只动 `cfg.theme` 这一块配色，度量与滚动条样式不动）。    /// 产品自己管配色就别调它：改完自己的再 `requestFrame()`。
    pub fn setDarkMode(self: *App, dark: bool) void {
        self.cfg.theme = if (dark) theme.dark() else theme.light();
        // 自绘标题栏是独立于 Theme 的一组颜色，不跟着换就会出现"浅色正文 + 黑标题栏"
        if (dark) {
            self.cfg.win.tb_color = .{ 0.086, 0.098, 0.125, 1 };
            self.cfg.win.tb_ink = .{ 0.55, 0.60, 0.68, 1 };
            self.cfg.win.tb_hover = .{ 0.20, 0.235, 0.31, 1 };
        } else {
            self.cfg.win.tb_color = .{ 0.965, 0.969, 0.976, 1 };
            self.cfg.win.tb_ink = .{ 0.30, 0.33, 0.38, 1 };
            self.cfg.win.tb_hover = .{ 0.88, 0.90, 0.93, 1 };
        }
        // self_draw=false 时才走系统 caption，这两条在自绘模式下只是记账
        self.cfg.win.caption_dark = dark;
        _ = win32.setCaptionDark(self.win.hwnd, dark);
        // 字色极性变了 → 覆盖率 gamma 要按新极性重折，已烘字形随之整批作废
        self.applyTextGamma();
        self.needs_frame = true;
        self.force_full = true; // 整屏换色，这一帧脏矩形账本没有意义
    }

    /// 跟随系统的「应用外观」：立刻读一次并套上，之后系统改深浅就自动跟。
    /// 读不到注册表就保持当前配色，但跟随开关照开（以后系统发来消息时再试）。
    pub fn followSystemTheme(self: *App) void {
        self.follow_system = true;
        const now = theme.systemPrefersDark();
        if (now) |d| {
            self.system_dark = d;
            self.setDarkMode(d);
            std.debug.print("[sys] 跟随系统外观：现在是 {s}\n", .{if (d) "深色" else "浅色"});
        } else {
            std.debug.print("[sys] 跟随系统外观：读不到 AppsUseLightTheme，先按当前配色\n", .{});
        }
    }

    /// 系统外观可能变了：重读，**只在值真的变了**时才换板（一次切换系统会连发几条消息）。
    /// 没开跟随时只更新记忆值，不碰配色——产品可能自己管配色。
    fn onSystemTheme(self: *App) void {
        const now = theme.systemPrefersDark() orelse {
            if (self.follow_system) std.debug.print("[sys] 读不到系统外观，保持现状\n", .{});
            return;
        };
        const changed = if (self.system_dark) |old| old != now else true;
        self.system_dark = now;
        if (!changed) {
            std.debug.print("[sys] 系统外观 = {s}（没变，不重绘）\n", .{if (now) "深色" else "浅色"});
            return;
        }
        std.debug.print("[sys] 系统外观变了 → {s}\n", .{if (now) "深色" else "浅色"});
        if (self.follow_system) self.setDarkMode(now);
        self.hookSystem(.{ .theme_dark = now });
    }

    /// 系统字体/非客户区度量变了：字形缓存与度量必须整批作废，否则行高按旧的算。
    fn onSystemFonts(self: *App) void {
        if (self.text) |*t| t.refreshFonts();
        self.needs_frame = true;
        self.force_full = true;
        self.hookSystem(.{ .font_changed = {} });
    }

    /// `WM_SETTINGCHANGE` 的 lParam 是设置名（宽字符，0 = 一批都变了）。
    fn onSettingChange(self: *App, l_param: isize) void {
        if (l_param == 0) {
            self.onSystemTheme();
            self.onSystemFonts();
            return;
        }
        const p: [*:0]const u16 = @ptrFromInt(@as(usize, @intCast(l_param)));
        var buf: [96]u8 = undefined;
        const n = std.unicode.utf16LeToUtf8(&buf, std.mem.span(p)) catch return;
        const name = buf[0..n];
        if (std.mem.eql(u8, name, "ImmersiveColorSet")) {
            self.onSystemTheme();
        } else if (std.mem.eql(u8, name, "WindowMetrics") or
            std.mem.eql(u8, name, "Environment"))
        {
            self.onSystemFonts();
        }
    }

    /// demo 文案二选一（中文 / 英文）。产品侧不需要这个：自己的文案自己管。
    inline fn L(self: *const App, zh: []const u8, en: []const u8) []const u8 {
        return if (self.ui.ui_lang_en) en else zh;
    }

    fn hookSystem(self: *App, ev: SystemEvent) void {
        if (self.view_hook.on_system) |f| {
            var api = ViewApi{ .host = self, .scene = null, .scale = self.scale, .client_w = @floatFromInt(self.size[0]), .client_h = @floatFromInt(self.size[1]) };
            f(self.view_hook.ctx, &api, ev);
            self.needs_frame = true;
        }
    }

    /// 显卡设备丢失后的整条恢复：重建后端 → 图集整张重传 → 通知产品重传自己的纹理。
    ///
    /// 为什么图集能整张重传而不是重烘字形：字形位图在 CPU 那张 `atlas.Sheet` 上，
    /// GPU 上只是它的镜像。所以这一层不需要作废字形缓存（那是系统换字体才要干的事），
    /// `setAtlas` 一次就全回来了。省下的是几百个字形重新 hinting 的时间。
    fn recoverGpu(self: *App) void {
        const b = if (self.backend) |*x| x else return;
        std.debug.print("[gpu] 设备丢失（reason=0x{x}），开始重建\n", .{@as(u32, @bitCast(b.removedReason()))});
        b.recreate() catch {
            self.gpu_dead = true;
            return;
        };
        self.gpu_dead = false;
        if (self.sheet) |sh| {
            b.setAtlas(sh.width, sh.height, sh.pixels) catch |e| {
                std.debug.print("[gpu] 图集重传失败：{s}\n", .{@errorName(e)});
            };
            std.debug.print("[gpu] 图集已重传 {d}x{d}（字形缓存未作废，靠整张重传回来）\n", .{ sh.width, sh.height });
        }
        // 产品自己的纹理：槽位已经空了，旧 TexId 全部失效
        if (self.view_hook.on_device_lost) |f| {
            var api = ViewApi{ .host = self, .scene = null, .scale = self.scale, .client_w = @floatFromInt(self.size[0]), .client_h = @floatFromInt(self.size[1]) };
            f(self.view_hook.ctx, &api, b.rebuilds);
        }
        // 重建后的画布是空的，下一帧必须整屏重画
        self.force_full = true;
        self.needs_frame = true;
    }

    /// 原生文件对话框（`open` / `save`），路径 UTF-8 写进 `buf`，返回 `buf` 里的切片。    /// 取消、或路径比 `buf` 长，都返回 null（不截断、不猜）。
    ///
    /// 默认走新式 `IFileDialog`：Win10/11 上是资源管理器式对话框，`opts.folder` 可以选目录，
    /// `opts.dark` 让它跟随应用的深色外观（best-effort）。`opts.legacy` 退回 `comdlg32`。
    ///
    /// **同步模态，但帧不停**：对话框开着的时候外层消息泵被卡住（`Show` 跑自己的
    /// 模态循环），动画/视频本该跟着停；这里开一个 16ms 节拍器，靠嵌套循环里的
    /// `WM_TIMER` 把帧推出去，所以"对话框盖在主窗口上、后面还在动"是正常现象。
    /// 仍然是阻塞调用：返回时用户已经选完（或取消）。所以只在用户点了按钮之后调一次，
    /// 别在每帧或 `on_event` 的滚动路径里调。
    pub fn askFile(
        self: *App,
        buf: []u8,
        kind: dialog.Kind,
        title: []const u8,
        filters: []const dialog.Filter,
        initial: []const u8,
        def_ext: []const u8,
        opts: dialog.Opts,
    ) ?[]const u8 {
        self.beginModalPump();
        defer self.endModalPump();
        return dialog.pickEx(buf, self.win.hwnd, kind, title, filters, initial, def_ext, opts);
    }

    /// 开模态期节拍器。已经开着就什么都不做（嵌套弹对话框时外层的够用）。
    fn beginModalPump(self: *App) void {
        if (self.modal_tick_on) return;
        self.modal_frames = 0;
        self.modal_t0 = GetTickCount64();
        if (win32.SetTimer(self.win.hwnd, modal_tick_id, modal_tick_ms, null) != 0) {
            self.modal_tick_on = true;
        }
    }

    /// 关节拍器并打一行自证日志：本次对话框开着期间画了多少帧、合多少 fps。
    fn endModalPump(self: *App) void {
        if (!self.modal_tick_on) return;
        _ = win32.KillTimer(self.win.hwnd, modal_tick_id);
        self.modal_tick_on = false;
        const dt = GetTickCount64() -% self.modal_t0;
        self.modal_t0 = 0;
        const fps: f64 = if (dt == 0) 0 else @as(f64, @floatFromInt(self.modal_frames)) * 1000.0 / @as(f64, @floatFromInt(dt));
        std.debug.print("[dialog] 模态期出帧 {d} 帧 / {d}ms ≈ {d:.1} fps（{d}ms 节拍）\n", .{ self.modal_frames, dt, fps, modal_tick_ms });
    }

    /// 注册一个周期定时器，到点给 `ViewHook.on_event` 发 `Event.timer`。
    ///
    /// 返回句柄（≥100），交给 `killTimer` 注销；返回 0 表示开不出来（系统拒绝或 id 用尽）。
    /// 句柄只在 `on_event` 里比对，消费方不要自己猜 id 规律。
    /// 想立刻开始走第一个周期就 `killTimer` 再 `setTimer`。
    pub fn setTimer(self: *App, ms: u32) usize {
        const id = hookIdAlloc(&self.hook_timer_next) orelse return 0;
        if (win32.SetTimer(self.win.hwnd, id, ms, null) == 0) return 0;
        return id;
    }

    /// 注销 `setTimer` 返回的句柄。传 0、外部的 100 以下、已注销过的都安全无副作用。
    pub fn killTimer(self: *App, h: usize) void {
        if (h < hook_timer_base) return;
        _ = win32.KillTimer(self.win.hwnd, h);
    }

    /// 第 1 阶段：台头行——尺寸、缩放、配置指纹。
    /// 配置指纹只吃几个"会改变布局"的数字；比 ini 原文更稳（注释/顺序换了不算变）。
    fn recHead(self: *App) void {
        var cbuf: [128]u8 = undefined;
        const ct = std.fmt.bufPrint(&cbuf, "{d},{d},{d},{d},{d},{d}", .{
            self.cfg.metrics.win_w,    self.cfg.metrics.win_h,
            self.cfg.metrics.min_w,    self.cfg.metrics.min_h,
            self.cfg.metrics.atlas_px, self.cfg.metrics.row_h,
        }) catch return;
        var sbuf: [16]u8 = undefined;
        const sig = flight.sigText(flight.fnvMix(flight.Recorder.fnv_offset, ct), &sbuf);
        self.rec.line("{{\"k\":\"head\",\"w\":{d},\"h\":{d},\"scale\":{d:.2},\"cfg\":\"{s}\"}}", .{
            self.size[0], self.size[1], self.scale, sig,
        });
    }

    /// 记一条归一化事件。**在交给外部之前记**——记的是"框架看到了什么"，
    /// 不是"外部认领了没有"；认领与否由后续帧摘要体现。
    fn recEvent(self: *App, ev: Event) void {
        if (!self.rec.on) return;
        const f = self.frames;
        switch (ev) {
            .click => |id| self.rec.line("{{\"k\":\"ev\",\"f\":{d},\"t\":\"click\",\"id\":{d}}}", .{ f, id }),
            .key => |code| self.rec.line("{{\"k\":\"ev\",\"f\":{d},\"t\":\"key\",\"code\":{d}}}", .{ f, code }),
            .timer => |h| self.rec.line("{{\"k\":\"ev\",\"f\":{d},\"t\":\"timer\",\"h\":{d}}}", .{ f, h }),
            .wake => self.rec.line("{{\"k\":\"ev\",\"f\":{d},\"t\":\"wake\"}}", .{f}),
            .drop => self.rec.line("{{\"k\":\"ev\",\"f\":{d},\"t\":\"drop\"}}", .{f}),
            .wheel => |w| self.rec.line("{{\"k\":\"ev\",\"f\":{d},\"t\":\"wheel\",\"x\":{d:.1},\"y\":{d:.1},\"d\":{d:.1}}}", .{ f, w.x, w.y, w.delta }),
            .move => |m| self.rec.line("{{\"k\":\"ev\",\"f\":{d},\"t\":\"move\",\"x\":{d:.1},\"y\":{d:.1}}}", .{ f, m.x, m.y }),
            .drag => |d| self.rec.line("{{\"k\":\"ev\",\"f\":{d},\"t\":\"drag\",\"ph\":\"{s}\",\"x\":{d:.1},\"y\":{d:.1},\"sid\":{d}}}", .{
                f,
                switch (d.phase) {
                    .start => "s",
                    .move => "m",
                    .end => "e",
                },
                d.x,
                d.y,
                d.sid,
            }),
            .tray => |t| self.rec.line("{{\"k\":\"ev\",\"f\":{d},\"t\":\"tray\",\"a\":\"{s}\"}}", .{ f, switch (t) {
                .click => "click",
                .command => "cmd",
                .menu_closed => "closed",
                .balloon_click => "balloon",
            } }),
            .hotkey => |id| self.rec.line("{{\"k\":\"ev\",\"f\":{d},\"t\":\"hotkey\",\"id\":{d}}}", .{ f, id }),
            .thumb_click => |id| self.rec.line("{{\"k\":\"ev\",\"f\":{d},\"t\":\"thumb\",\"id\":{d}}}", .{ f, id }),
        }
    }

    /// 记一个可见字符（`WM_CHAR` / `WM_IME_CHAR` 的落点）。编辑回放要靠它还原输入序列。
    fn recChar(self: *App, cp: u32) void {
        if (!self.rec.on) return;
        self.rec.line("{{\"k\":\"char\",\"f\":{d},\"c\":{d}}}", .{ self.frames, cp });
    }

    /// 记一帧摘要 + 结构化指纹。指纹只覆盖字段，不覆盖像素（跨机器比 sig，不比像素）。
    fn recFrame(self: *App, full: bool, nodes: usize, changed: u32, st: anytype, quads: usize, cap: usize) void {
        if (!self.rec.on) return;
        var sbuf: [160]u8 = undefined;
        const key = std.fmt.bufPrint(&sbuf, "{d}|{d}|{d}|{d}|{d}|{d}|{d}|{d}|{d}|{d}|{d}|{d}", .{
            self.frames, @intFromBool(full), nodes,
            changed,     st.dirty_rects,     st.dirty_x,
            st.dirty_y,  st.dirty_w,         st.dirty_h,
            st.dirty_px, quads,              cap,
        }) catch return;
        var hbuf: [16]u8 = undefined;
        const sig = flight.sigText(flight.fnvMix(flight.Recorder.fnv_offset, key), &hbuf);
        self.rec.line(
            "{{\"k\":\"frame\",\"f\":{d},\"full\":{s},\"nodes\":{d},\"changed\":{d},\"rects\":{d},\"x\":{d},\"y\":{d},\"w\":{d},\"h\":{d},\"px\":{d},\"quads\":{d},\"cap\":{d},\"build_us\":{d},\"pack_us\":{d},\"diff_us\":{d},\"render_us\":{d},\"sig\":\"{s}\"}}",
            .{
                self.frames,                     if (full) "true" else "false",  nodes,
                changed,                         st.dirty_rects,                 st.dirty_x,
                st.dirty_y,                      st.dirty_w,                     st.dirty_h,
                st.dirty_px,                     quads,                          cap,
                self.stat.prof_build_ns / 1000,  self.stat.prof_quads_ns / 1000, self.stat.prof_diff_ns / 1000,
                self.stat.prof_render_ns / 1000, sig,
            },
        );
    }

    /// 把一条事件转给外部。返回 true = 外部已消费。
    /// 消费后自动请求一帧 —— 外面的状态变了，画面通常要跟着变。
    fn hookEvent(self: *App, ev: Event) bool {
        self.recEvent(ev);
        const f = self.view_hook.on_event orelse return false;
        var api = ViewApi{ .host = self, .scene = null, .scale = self.scale, .client_w = @floatFromInt(self.size[0]), .client_h = @floatFromInt(self.size[1]) };
        if (!f(self.view_hook.ctx, &api, &ev)) return false;
        self.needs_frame = true;
        return true;
    }

    pub fn run(self: *App) !void {
        // 启动计时的中点：此刻之前的都是"进程起来了、还没进消息循环"
        self.boot_run_ms = bootElapsedMs();

        // 调试开关：ZFLY_DEMO_IME=1 时伪造一段合成串。
        // 真 IME 只在中文输入法出来组合态时才走那条分支，而微软拼音在这台老机上
        // 未必总能拉到中文态（keybd_event 打拼音经常直接出英文字母），
        // 所以留一个不依赖 IME 的注入口，专门量合成串的落位和宽度。
        var envbuf: [64]u16 = undefined;
        if (win32.GetEnvironmentVariableW(@ptrCast(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_DEMO_IME")), &envbuf, envbuf.len) > 0 and envbuf[0] == '1') {
            {
                _ = self.editor.insert("abc");
                const s = "nihao";
                @memcpy(self.ime_comp[0..s.len], s);
                self.ime_comp_len = s.len;
                self.ime_state.start();
                self.setEditFocus(true);
                self.needs_frame = true;
                std.debug.print("[demo] 伪造合成串 \"{s}\"，框内正文 \"abc\"\n", .{s});
            }
        }

        // ZFLY_BENCH=1：打开分段计时（默认关，全 false/0，不进热路径）
        {
            var bb: [16]u16 = undefined;
            if (win32.GetEnvironmentVariableW(@ptrCast(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_HITDUMP")), &bb, bb.len) > 0 and (bb[0] == '1' or bb[0] == '2')) {
                self.hit_dump = if (bb[0] == '2') 2 else 1;
                if (self.hit_dump == 1) {
                    std.debug.print("[hit] 命中表逐条转储已开（ZFLY_HITDUMP=1：条数变了才打）\n", .{});
                } else {
                    std.debug.print("[hit] 命中表逐条转储已开（ZFLY_HITDUMP=2：每帧都打，带帧号和中心点回读校验）\n", .{});
                }
            }
            if (win32.GetEnvironmentVariableW(@ptrCast(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_DIRTY")), &bb, bb.len) > 0 and bb[0] == '1') {
                self.stat.dirty_probe = true;
                std.debug.print("[dirty] 脏区账本逐帧转储已开（ZFLY_DIRTY=1）\n", .{});
            }
            if (win32.GetEnvironmentVariableW(@ptrCast(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_DIFF_WHY")), &bb, bb.len) > 0 and bb[0] == '1') {
                scene.diff_mod_pub.debug_why = true;
                std.debug.print("[why] 差异归因已开（ZFLY_DIFF_WHY=1：每处变化打「哪一项变了」）\n", .{});
            }
            if (win32.GetEnvironmentVariableW(@ptrCast(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_BLIT_DIRTY")), &bb, bb.len) > 0 and bb[0] == '1') {
                if (self.backend) |*bk| bk.blit_dirty = true;
                std.debug.print("[bench] blit 收窄到脏区包围盒（实验）\n", .{});
            }
            if (win32.GetEnvironmentVariableW(@ptrCast(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_DIRTY_CHECK")), &bb, bb.len) > 0 and (bb[0] == '1' or bb[0] == '2')) {
                self.stat.dirty_check = if (bb[0] == '2') 2 else 1;
                if (self.backend) |*bk| bk.cov_check = true;
                if (self.stat.dirty_check == 2) {
                    std.debug.print("[cov] 噪声底自检已开（ZFLY_DIRTY_CHECK=2：整屏帧 vs 整屏帧，差异都是平台噪声）\n", .{});
                } else {
                    std.debug.print("[cov] A/B 脏区自检已开（ZFLY_DIRTY_CHECK=1：部分帧存 A，同帧整屏重绘比 B）\n", .{});
                }
                if (win32.GetEnvironmentVariableW(@ptrCast(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_DIRTY_CHECK_EVERY")), &bb, bb.len) > 0) {
                    var v: u32 = 0;
                    for (bb[0..@min(bb.len, 4)]) |c| {
                        if (c < '0' or c > '9') break;
                        v = v * 10 + (c - '0');
                    }
                    if (v >= 1) self.stat.dirty_check_every = v;
                }
            }
            if (win32.GetEnvironmentVariableW(@ptrCast(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_PAINT_PROBE")), &bb, bb.len) > 0 and (bb[0] >= '1' and bb[0] <= '3')) {
                const lvl: u32 = switch (bb[0]) {
                    '1' => 1,
                    '2' => 2,
                    else => 3,
                };
                if (self.backend) |*bk| bk.paint_probe = lvl;
                const what = switch (lvl) {
                    1 => "清底画品红、不装图元（看截图）",
                    2 => "正常画、纹理摁成纯色",
                    else => "清底后回读，逐块报没清干净多少像素",
                };
                std.debug.print("[paint] 清底探针已开（ZFLY_PAINT_PROBE={d}：{s}）\n", .{ lvl, what });
            }
            if (win32.GetEnvironmentVariableW(@ptrCast(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_BENCH")), &bb, bb.len) > 0 and bb[0] == '1') {
                self.stat.bench_on = true;
                if (self.backend) |*bk| bk.bench_on = true;
                // 探针：字形的 GDI / 超采样 / 分配+blit+上传 三段计时（Text.init 已在此前完成）
                if (self.text) |*t| {
                    t.bench = true;
                    t.tb_cpu_start = win32.threadCpuNs();
                }
                std.debug.print("[bench] 已启用分段计时，每 120 帧汇总一行\n", .{});
            }
            // 纹理池 + 解码即缩放的真机数字（同一张 1920×1080 图，原尺寸传 vs 先缩再传）
            var tb4: [16]u16 = undefined;
            if (win32.GetEnvironmentVariableW(@ptrCast(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_DEMO_TEXBENCH")), &tb4, tb4.len) > 0 and tb4[0] == '1') {
                self.texBench();
            }
            // 图片管线：去重 + 后台取图/解码，主线程只收指针（`ZFLY_DEMO_PIPEBENCH=1`）
            var pb4: [16]u16 = undefined;
            if (win32.GetEnvironmentVariableW(@ptrCast(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_DEMO_PIPEBENCH")), &pb4, pb4.len) > 0 and pb4[0] == '1') {
                self.pipeBench();
            }
        }

        // cfg 自动热重载：默认开；`ZFLY_CFG_WATCH=0` 可关（要绝对零唤醒时用）
        {
            var wb: [16]u16 = undefined;
            const off = win32.GetEnvironmentVariableW(@ptrCast(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_CFG_WATCH")), &wb, wb.len) > 0 and wb[0] == '0';
            if (!off) {
                self.cfg_stamp = self.cfgIniStamp();
                self.cfg_timer_id = win32.SetTimer(self.win.hwnd, cfg_watch_timer_id, cfg_watch_ms, null);
                std.debug.print("[cfg] 自动热重载已开（每 {d}ms 比对 {s}；ZFLY_CFG_WATCH=0 可关）\n", .{ cfg_watch_ms, self.activeIniName() });
            }
        }

        var msg: win32.MSG = undefined;
        while (true) {
            // 1) 先抽干消息队列（PeekMessage + Dispatch 只改状态，不做重活）
            while (win32.PeekMessageW(&msg, null, 0, 0, win32.PM_REMOVE) != 0) {
                if (msg.message == WM_QUIT) return;
                _ = win32.TranslateMessage(&msg);
                _ = win32.DispatchMessageW(&msg);
                // 有外部消息（输入 / 尺寸 / 重绘请求）才允许刷新 HUD 数字。
                // 光标闪烁的 WM_TIMER 不算：否则每闪一下面板里的帧号/耗时都变，
                // 面板那块 279×79 跟着重画，闪烁成本凭空翻六倍
                if (msg.message != win32.WM_TIMER) self.stat.hud_stale = true;
            }
            // 2) 谁有变化画谁（多窗口共用一个泵）；都没有就阻塞等消息 → 静止零 CPU
            if (!pumpAll() and win32.WaitMessage() == 0) return;
        }
    }

    /// 按显示尺寸挑最接近（不小于）的一档预烘图标，缩放比不超过 ~2 倍
    fn iconFor(self: *App, i: usize, px: f32) atlas.Region {
        var k: usize = self.icon_sizes.len - 1;
        for (self.icon_sizes, 0..) |sz, idx| {
            if (px <= @as(f32, @floatFromInt(sz)) + 1.0) {
                k = idx;
                break;
            }
        }
        return self.icons[i][k];
    }

    // ---- 视图：状态进、scene 树出 ----
    /// takeover + 自绘标题栏 = 一条看不见的死区：命中侧把客户区顶部 titlebar_h 判成
    /// HTCAPTION 吞掉点击，但框架在接管模式下不画标题栏。只警告一次，别每帧刷屏。
    var g_warned_takeover_dead_zone = false;
    /// 只回答"这一帧该不该打这条警告"，打印留在调用点 —— 这样"只打一次"能被单测直接断言，
    /// 不用去抓 stderr。
    fn shouldWarnTakeoverDeadZone(self_draw: bool) bool {
        if (g_warned_takeover_dead_zone) return false;
        g_warned_takeover_dead_zone = true;
        return self_draw;
    }
    fn buildView(self: *App, sc: *scene.Scene, s: f32, refs: *ViewRefs) !void {
        // 整树接管。消费方把整棵树自己建了，框架这条 demo 视图就不该再垫在底下
        // （否则会出现「产品界面下面还透着一层 demo 面板」的双层）。
        if (self.view_hook.takeover) |f| {
            if (shouldWarnTakeoverDeadZone(g_self_draw)) {
                std.debug.print(
                    "[takeover] 接管模式框架不画标题栏，但客户区顶部 {d:.0}px 仍按 HTCAPTION 命中（点击会被当拖标题吞掉）。" ++
                        "要么自己在 scene 里从 y=0 画标题栏，要么设 win.self_draw=false\n",
                    .{self.cfg.metrics.titlebar_h * s},
                );
            }
            var api = ViewApi{ .host = self, .scene = sc, .scale = s, .refs = refs, .client_w = @floatFromInt(self.size[0]), .client_h = @floatFromInt(self.size[1]) };
            f(self.view_hook.ctx, &api);
            return;
        }
        // 产品侧验收页：侧栏 + 搜索 + 表格 + 状态栏
        if (self.ui.product_page) {
            try self.buildProductPage(sc, s);
            return;
        }
        const th = self.cfg.theme;
        const m = self.cfg.metrics;
        const ss = self.cfg.scroll;
        const accent = if (self.accent_swap) th.accent_alt else th.accent;
        const ink = th.ink;
        const ink_dim = th.ink_dim;
        const ink_faint = th.ink_faint;
        const none = [4]f32{ 0, 0, 0, 0 };
        const root = sc.root;

        // 列表的视口与内容尺寸：滚轮夹紧、滚动条位置都靠这两个数
        const client_h: f32 = @floatFromInt(self.size[1]);
        // 客户区顶部被自绘标题栏 + 发丝线 + 工具栏吃掉，列表视口只算剩下的
        const chrome_h: f32 = m.topbar_h * s + (if (g_self_draw) m.titlebar_h * s + @max(1, s) else 0);
        const view_h: f32 = @max(m.view_min_h * s, client_h - chrome_h - m.body_pad * 2 * s);
        const row_pitch = (m.row_h + m.row_gap) * s;
        const content_h: f32 = @as(f32, @floatFromInt(row_count)) * m.row_h * s +
            @as(f32, @floatFromInt(row_count - 1)) * m.row_gap * s;
        const max_scroll = @max(0, content_h - view_h);

        // 焦点可见：只在"焦点刚变化"这一帧动滚动位置，
        // 否则滚轮往下滚时会被仍停在旧行的焦点一把拽回去
        if (self.focus_reveal) {
            if (self.focus) |f| {
                if (f >= sid_row_base and f < sid_row_base + @as(u32, @intCast(row_count))) {
                    const i: f32 = @floatFromInt(f - sid_row_base);
                    const top = i * row_pitch;
                    const bottom = top + m.row_h * s;
                    if (top < self.scroll) self.scroll = top;
                    if (bottom > self.scroll + view_h) self.scroll = bottom - view_h;
                }
            }
            self.focus_reveal = false;
        }
        self.scroll = std.math.clamp(self.scroll, 0, max_scroll);

        // ---- 自绘标题栏 ----
        // 系统 caption 已被 WM_NCCALCSIZE 抹掉，这一条就是真正的标题栏：
        // 底色**可以带 alpha**（系统 caption 永远给不了这个自由度），
        // 顺手做 2% 的上下渐变当高光——一个 quad，零额外图元。
        if (g_self_draw) {
            const wc = self.cfg.win;
            const tb = try sc.box(root, .{
                .axis = .row,
                .height = m.titlebar_h * s,
                .pad = .{ m.tb_pad_l * s, 0, 0, 0 },
                .gap = 0,
                .cross_align = .center,
            }, wc.tb_color, 0);
            _ = tb.gradient(elevate(wc.tb_color, 0.02), wc.tb_color);
            _ = try sc.label(tb, .{}, self.cfg.title, m.size_titlebar * s, wc.tb_ink, 400, false);
            _ = try sc.spacer(tb, 1);
            for (0..3) |i| {
                const id = sid_tb_btn_base + @as(u32, @intCast(i));
                const hot = (self.hover == id);
                const bg = if (!hot) none else if (i == 2) wc.tb_close else wc.tb_hover;
                const b = try sc.box(tb, .{
                    .axis = .row,
                    .width = m.tb_btn_w * s,
                    .height = m.titlebar_h * s,
                    .main_align = .center,
                    .cross_align = .center,
                }, bg, 0);
                b.hit_id = id;
                switch (i) {
                    // 最小化：一根横杠
                    0 => {
                        _ = try sc.box(b, .{ .width = 10 * s, .height = @max(1, 1.4 * s) }, wc.tb_ink, 0);
                    },
                    // 最大化：只描边不填充的方框 —— 正好用上新的描边管线
                    1 => {
                        const g = try sc.box(b, .{ .width = 10 * s, .height = 10 * s }, none, 0);
                        _ = g.outline(1.2 * s, wc.tb_ink);
                    },
                    else => {
                        _ = try sc.label(b, .{}, "×", 14 * s, wc.tb_ink, 400, false);
                    },
                }
            }
            // 标题栏与工具栏之间的发丝线
            _ = try sc.box(root, .{ .height = @max(1, s) }, th.border, 0);
        }

        // ---- 顶栏（工具栏）----
        const bar = try sc.box(root, .{
            .axis = .row,
            .height = m.topbar_h * s,
            .pad = .{ m.topbar_pad_l * s, 0, m.topbar_pad_r * s, 0 },
            .gap = m.topbar_gap * s,
            .cross_align = .center,
        }, th.bar, 0);
        _ = try sc.box(bar, .{ .width = m.accent_bar_w * s, .height = m.topbar_h * s }, accent, 0);
        _ = try sc.spacer(bar, 1);
        _ = try sc.label(bar, .{}, self.L("M4 · 滚动与焦点", "M4 · Scroll and focus"), m.size_caption * s, ink_dim, 400, false);
        for (0..4) |i| {
            const ic = self.iconFor(i, m.icon_size * s);
            _ = try sc.image(bar, .{ .width = m.icon_size * s, .height = m.icon_size * s }, .{ ic.u0, ic.v0, ic.u1, ic.v1 });
        }
        // 顶栏菜单按钮：点它展开浮层（浮层在 solveRoot 之后才建，这里只留锚点）
        {
            // 控件集试用点：原来这里是手搓的 box + label + 手判 hover，
            // 现在换成 widgets.Button（宽度跟图标一样、内容居中、展开时保持亮）
            const mb = widgets.Button{
                .id = sid_menu_btn,
                .label = "⋯",
                .width = m.icon_size,
                .height = m.icon_size,
                .style = .{
                    .bg = none,
                    .bg_hot = th.row_hover,
                    .fg = ink,
                    .fg_hot = ink,
                    .radius = 6,
                    .pad_x = 0,
                    .pad_y = 0,
                    .font_size = m.size_row,
                    .weight = 400,
                },
            };
            refs.menu_btn = try mb.drawWith(sc, bar, self.hover == sid_menu_btn or self.menu_open, s);
        }

        // 验收钩子：有示例纹理时在工具栏下面铺一条 100×100 的图（默认没有）
        if (self.test_tex) |t| {
            const row = try sc.box(root, .{
                .axis = .row,
                .height = 100 * s,
                .pad = .{ m.body_pad * s, 0, 0, 0 },
            }, none, 0);
            _ = try sc.imageTex(row, .{ .width = 100 * s, .height = 100 * s }, t, .{ 0, 0, 1, 1 });
        }

        // ---- 主体：左侧滚动列表 + 右侧卡片 ----
        const body = try sc.box(root, .{
            .axis = .row,
            .grow = 1,
            .pad = .{ m.body_pad * s, m.body_pad * s, m.body_pad * s, m.body_pad * s },
            .gap = m.body_gap * s,
        }, none, 0);

        const side = try sc.box(body, .{
            .axis = .column,
            .width = m.sidebar_w * s,
            .gap = m.sidebar_gap * s,
            .cross_align = .stretch,
        }, none, 0);
        _ = try sc.label(side, .{}, self.L("组件清单 · 滚轮 / Tab / 空格", "Components · wheel / Tab / Space"), m.size_caption * s, ink_dim, 400, false);

        const sv = try sc.box(side, .{
            .axis = .row,
            .height = view_h,
            .gap = m.list_gap * s,
            .cross_align = .stretch,
        }, none, 0);

        // 列表本体：固定视口 + 裁剪 + 滚动偏移（18 行全在场景里，不做虚拟化）
        const list = try sc.box(sv, .{
            .axis = .column,
            .grow = 1,
            .gap = m.row_gap * s,
            .cross_align = .stretch,
        }, none, 0);
        list.clips = true;
        list.scroll_y = self.scroll;
        refs.list = list;

        for (0..row_count) |i| {
            const id = sidRow(i);
            const hot = (self.hover == id);
            const down = (self.pressed == id);
            const focused = (self.focus == id);
            const rowbox = try sc.box(list, .{
                .axis = .row,
                .height = m.row_h * s,
                .pad = .{ m.row_pad_x * s, 0, m.row_pad_x * s, 0 },
                .gap = m.row_gap_inner * s,
                .cross_align = .center,
            }, if (down) accent else if (hot) th.row_hover else if (focused) th.focus else th.row, m.row_radius * s);
            rowbox.hit_id = id;
            rowbox.tabbable = true;
            if (hot) refs.hover_row = rowbox;
            _ = try sc.box(rowbox, .{
                .width = (if (focused) m.row_bar_w_focus else m.row_bar_w) * s,
                .height = m.row_bar_h * s,
            }, accent, 1.5 * s);
            _ = try sc.label(rowbox, .{}, self.L(row_labels[i], row_labels_en[i]), m.size_row * s, if (focused) .{ 1, 1, 1, 1 } else ink, 400, false);
        }

        // 滚动条：侧栏的手搓版本换成控件（竖轴 + 非线性 bias，观感照旧）
        refs.view_h = view_h;
        refs.max_scroll = max_scroll;
        if (content_h > view_h) {
            const sb_bar = widgets.scrollbar.Bar{
                .track_h = view_h,
                .view = view_h,
                .content = content_h,
                .offset = self.scroll,
                .axis = .vertical,
                .bias = ss.bias,
                .style = .{
                    .track_w = ss.width,
                    .thumb_w = ss.width,
                    .radius = ss.radius,
                    .min_len = ss.min_thumb,
                    .flush = true, // 侧栏滑块贴满轨道两端（老观感：不留 2px）
                    .track = ss.track,
                    .thumb = accent,
                    .hover = elevate(accent, 0.12),
                    .active = elevate(accent, 0.16),
                },
            };
            const hot = (self.hover == sid_scroll_thumb or self.drag);
            if (try widgets.scrollbar.draw(sc, sv, sb_bar, s, .{ .hovered = hot, .dragging = self.drag }, .{
                .track = sid_scroll_track,
                .thumb = sid_scroll_thumb,
            })) |d| {
                refs.rail = d.rail;
                refs.thumb = d.thumb;
            }
        } else {
            // 不滚的时候也要占住那条宽度，否则列表会横向长 12px
            _ = try sc.box(sv, .{ .width = ss.width * s }, none, 0);
        }

        // ---- 右侧卡片 ----
        const card = try sc.box(body, .{
            .axis = .column,
            .grow = 1,
            .pad = .{ m.card_pad_x * s, m.card_pad_y * s, m.card_pad_x * s, m.card_pad_y * s },
            .gap = m.card_gap * s,
            .cross_align = .stretch,
        }, th.card, m.card_radius * s);
        // 1px 高光边：SDF 内推算环，一个 quad 出来（不是叠两层）
        _ = card.outline(@max(1, s), th.border);

        const ic = self.iconFor(3, m.icon_big * s);
        _ = try sc.image(card, .{ .width = m.icon_big * s, .height = m.icon_big * s }, .{ ic.u0, ic.v0, ic.u1, ic.v1 });
        _ = try sc.label(card, .{}, self.L("滚轮与焦点", "Scroll and focus"), m.size_card_title * s, ink, 600, false);
        _ = try sc.label(
            card,
            .{},
            self.L(
                "滚动容器只做三件事：布局照常算出内容高、子树按偏移平移、整棵子树带上裁剪矩形。裁剪没走 scissor（一个 pass 只有一个，跟脏区抢），而是在片元里 discard。焦点是另一条状态线，Tab 或上下键移动，视口自动把焦点行滚进可见区。",
                "A scroll container does three things: layout still measures the content height, the subtree is translated by the offset, and the whole subtree carries a clip rect. Clipping does not use a scissor (one per pass, and the dirty-region path wants it) — it discards in the pixel shader. Focus is a separate state line: Tab or the arrow keys move it and the viewport scrolls the focused row into view.",
            ),
            m.size_body * s,
            ink_dim,
            400,
            true,
        );

        const btn = try sc.box(card, .{
            .axis = .row,
            .width = m.button_w * s,
            .height = m.button_h * s,
            .cross_align = .center,
            .main_align = .center,
        }, accent, m.button_radius * s);
        btn.hit_id = sid_run;
        btn.tabbable = true;
        _ = btn.gradient(elevate(accent, 0.06), accent);
        _ = try sc.label(btn, .{}, self.L("开始运行", "Run it"), m.size_button * s, .{ 1, 1, 1, 1 }, 400, false);

        // ---- M6 单行输入框（文本编辑第二版：横向滚动 + 选区高亮）----
        // 结构：一个 row 容器（带裁剪）= 若干段 [文本 ± 选区底色] + 光标竖条。
        // 拆分点是「光标」「选区起」「选区止」，所以一段正好是"同一种样式"的最长区间。
        // 横向滚动不做像素级平移：整字符跳。这跟系统输入框的手感一致（不会切半个字），
        // 而且不需要给 scene 加水平偏移通道 —— 跳过前缀码点就够了。
        // 光标仍然不闪烁：闪烁要定时器，等于每帧都在变（见 README 15.1）。
        if (self.editor.multiline) {
            try self.buildEditMultiline(sc, card, s, m, refs);
        } else {
            // 焦点在外部输入框时，框架这颗 demo 输入框按"没聚焦"画
            const own = self.editFocusOwn();
            const eb = try sc.box(card, .{
                .axis = .row,
                .height = m.edit_h * s,
                .cross_align = .center,
                .pad = .{ m.edit_pad * s, 0, m.edit_pad * s, 0 },
                .gap = 0,
            }, if (own) th.input_focus else th.input_bg, m.edit_radius * s);
            eb.hit_id = sid_edit;
            eb.tabbable = true;
            eb.clips = true; // 超宽文本不许溢出到卡片外
            _ = eb.outline(@max(1, s), if (own) accent else th.border);
            refs.edit_box = eb;

            const etxt = self.editor.text();
            const cur = self.editor.cursor;
            const esize = m.size_row * s;
            const ecol = if (etxt.len == 0) ink_faint else ink;
            const t = if (self.text) |*tt| tt else return;

            // 合成串（IME 还没定稿的拼音）挂在光标处，只在界面上，不进 Editor
            const comp = if (own) self.ime_comp[0..self.ime_comp_len] else &[_]u8{};
            const comp_w: f32 = if (comp.len > 0) t.measure(comp, esize, 400) else 0;

            // avail 用上一帧的量（布局还没跑，这帧拿不到自己的宽）
            const avail = @max(0, self.edit_avail - m.edit_pad * 2 * s - m.caret_w * s);
            const total = t.measure(etxt, esize, 400) + comp_w;
            // prefix 是光标左边界；caret_end 是"光标 + 合成串末端"。
            // 组合时长串要不要滚，看的是后者——只按 prefix 算会把光标顶出框
            const prefix = t.measure(etxt[0..cur], esize, 400);
            const caret_end = prefix + comp_w;
            var skip_w: f32 = 0;
            var start_idx: usize = 0;
            if (total > avail) {
                const need = @max(@max(0, prefix - avail), caret_end - avail);
                while (start_idx < etxt.len) {
                    const nxt = text_edit.nextIndex(etxt, start_idx);
                    const w = t.measure(etxt[0..nxt], esize, 400);
                    if (w > need) break;
                    start_idx = nxt;
                    skip_w = w;
                }
            }
            self.edit_skip_w = skip_w;

            if (comp.len > 0) {
                // ---- 合成期专用：text[..cur] + [合成串 + 下划线] + 光标 + text[cur..] ----
                // 合成开始时选区已经按 Win32 规矩删掉了，这条分支不用管选区
                // 前缀/后缀常驻（内容为空时 walk 直接 return，不吐 quad，但节点在、序列稳定）
                _ = (try sc.label(eb, .{}, etxt[start_idx..cur], esize, ink, 400, false))
                    .keyed(key_edit_seg_base + @as(u32, @intCast(start_idx)));
                const clear: [4]f32 = .{ 0, 0, 0, 0 };
                // 高度必须显式给：cross 轴尺寸为 null 时，这个 column 会被按 width 撑高
                // （实测 comp_w≈42px → 整段比正文高 10px）。取"行高 + 1px 下划线"，
                // 和正文 label 一样高，row 里居中后基线就对齐了。
                const lh: f32 = @floatFromInt(t.lineHeightI(400, esize));
                const ccol = try sc.box(eb, .{
                    .axis = .column,
                    .width = comp_w,
                    .height = lh + @max(1, s),
                    .gap = 0,
                    .cross_align = .start,
                }, clear, 0);
                // 整棵"文字 + 下划线"子树只有组合期存在，是典型的"有/没有"节点。
                // 注意：**子树里每个节点都要打 key**——只给容器打，它的子节点仍是 keyless，
                // 容器消失时那两个无 key 的子节点照样把后面的兄弟顶歪（实测上屏那帧仍 638,838 px）。
                _ = ccol.keyed(key_ime_comp);
                _ = (try sc.label(ccol, .{ .width = comp_w }, comp, esize, ink, 400, false))
                    .keyed(key_ime_comp + 1);
                // 下划线用一个 1px 的 box —— 不需要给 scene 加"装饰线"概念
                _ = (try sc.box(ccol, .{ .width = comp_w, .height = @max(1, s) }, accent, 0))
                    .keyed(key_ime_comp + 2);
                {
                    // 同一条规则：不增删节点，颜色开合
                    const cc: [4]f32 = if (own) accent else none;
                    _ = (try sc.box(eb, .{ .width = @max(1, m.caret_w * s), .height = m.caret_h * s }, cc, 0))
                        .keyed(key_edit_caret);
                }
                // 后缀同上：常驻（空串不吐 quad），保证序列不随文本变化
                _ = (try sc.label(eb, .{}, etxt[cur..], esize, ink, 400, false))
                    .keyed(key_edit_seg_base + @as(u32, @intCast(cur)));
            } else {
                const sel = self.editor.selection();
                const sel_lo: usize = if (sel) |r| @max(r.lo, start_idx) else 0;
                const sel_hi: usize = if (sel) |r| @min(r.hi, etxt.len) else 0;
                const has_sel = sel != null and sel_hi > sel_lo;

                var pos = start_idx;
                // 光标竖条**永远建出来**，靠颜色开合（透明 = 看不见）。
                // 增删节点会让 diff 按位置配对整个错位：实测一次闪烁退化成
                // 684×975 的整屏脏区；一个 1px 透明 quad 则是零成本。
                // 合成期强制常显（输入法自己那套光标本来就不闪，这里跟着不闪才不打架）
                const caret_col: [4]f32 = if (own and (self.caret_on or self.ime_state.composing)) accent else none;
                if (cur == pos) {
                    _ = (try sc.box(eb, .{ .width = @max(1, m.caret_w * s), .height = m.caret_h * s }, caret_col, 0))
                        .keyed(key_edit_caret);
                }
                while (pos < etxt.len) {
                    // 段终点取"下一个样式边界"：光标 / 选区起 / 选区止
                    var stop: usize = etxt.len;
                    if (has_sel and sel_lo > pos) stop = @min(stop, sel_lo);
                    if (has_sel and sel_hi > pos) stop = @min(stop, sel_hi);
                    if (cur > pos) stop = @min(stop, cur);
                    const nxt = @max(stop, text_edit.nextIndex(etxt, pos));
                    const chunk = etxt[pos..nxt];
                    if (has_sel and pos >= sel_lo and nxt <= sel_hi) {
                        // 选中段：外面套个带底色的 box。宽度必须显式给（row 里不自算宽），
                        // 否则它会缩成 0，后面的文本全叠回起点
                        const cw = t.measure(chunk, esize, 400);
                        const sbg = try sc.box(eb, .{
                            .axis = .row,
                            .width = cw,
                            .height = (m.edit_h - 8) * s,
                            .cross_align = .center,
                        }, th.sel_bg, 2 * s);
                        _ = sbg.keyed(key_edit_sel_base + @as(u32, @intCast(pos)));
                        _ = (try sc.label(sbg, .{ .width = cw }, chunk, esize, ink, 400, false))
                            .keyed(key_edit_sel_text_base + @as(u32, @intCast(pos)));
                    } else {
                        _ = (try sc.label(eb, .{}, chunk, esize, ecol, 400, false))
                            .keyed(key_edit_seg_base + @as(u32, @intCast(pos)));
                    }
                    pos = nxt;
                    if (cur == pos) {
                        _ = (try sc.box(eb, .{ .width = @max(1, m.caret_w * s), .height = m.caret_h * s }, caret_col, 0))
                            .keyed(key_edit_caret);
                    }
                }
                // 空的时候叠一句提示；光标在最左侧也看得见。
                // 常驻节点：文本给空串时 walk 直接 return（不吐 quad），但节点在、序列稳定
                const ph_text: []const u8 = if (etxt.len == 0 and !has_sel and self.ime_comp_len == 0) self.L("点这里开始输入…", "Type here…") else "";
                _ = (try sc.label(eb, .{}, ph_text, esize, ink_faint, 400, false))
                    .keyed(key_edit_placeholder);
            }
        }

        // ---- 行内富文本示例：一条 text 节点带 runs（灰底 / 加粗 / 链接）----
        try self.buildRichDemo(sc, card, s, m);

        // ---- 帧统计面板：把 stderr 里的数字搬到界面上（调性能时不用再 grep 日志）----
        const st = self.hud;
        const line_a = if (self.ui.ui_lang_en)
            try std.fmt.allocPrint(sc.arena, "frame #{d}   full {d} / partial {d}   changed {d}", .{ self.stat.hud_frames, self.stat.hud_full, self.stat.hud_partial, self.stat.hud_changed })
        else
            try std.fmt.allocPrint(sc.arena, "帧 #{d}   全量 {d} / 局部 {d}   变化 {d}", .{ self.stat.hud_frames, self.stat.hud_full, self.stat.hud_partial, self.stat.hud_changed });
        const line_b = if (self.ui.ui_lang_en)
            try std.fmt.allocPrint(sc.arena, "dirty rects {d} {d}x{d} @({d},{d})   quads {d}/{d}", .{ st.dirty_rects, st.dirty_w, st.dirty_h, st.dirty_x, st.dirty_y, st.quads, self.stat.hud_quads })
        else
            try std.fmt.allocPrint(sc.arena, "脏区 {d} 块 {d}x{d} @({d},{d})   图元 {d}/{d}", .{ st.dirty_rects, st.dirty_w, st.dirty_h, st.dirty_x, st.dirty_y, st.quads, self.stat.hud_quads });
        const used_px = if (self.sheet) |sh| sh.used_px else 0;
        const cap_px = if (self.sheet) |sh| sh.capacityPx() else 1;
        const atlas_pct: u64 = if (cap_px == 0) 0 else used_px * 100 / cap_px;
        const evicted: u32 = if (self.text) |t| t.evicted else 0;
        const line_c = if (self.ui.ui_lang_en)
            try std.fmt.allocPrint(sc.arena, "verts {d}   batches {d}   blit {d} KB   atlas {d}% evicted {d}", .{ st.vertices, st.batches, st.copy_bytes / 1024, atlas_pct, evicted })
        else
            try std.fmt.allocPrint(sc.arena, "顶点 {d}   批次 {d}   回传 {d} KB   图集 {d}% 淘汰 {d}", .{ st.vertices, st.batches, st.copy_bytes / 1024, atlas_pct, evicted });
        const line_d = if (self.ui.ui_lang_en)
            try std.fmt.allocPrint(sc.arena, "time build {d} / pack {d} / diff {d} / render {d} us", .{ self.stat.prof_build_ns / 1000, self.stat.prof_quads_ns / 1000, self.stat.prof_diff_ns / 1000, self.stat.prof_render_ns / 1000 })
        else
            try std.fmt.allocPrint(sc.arena, "耗时 建{d} / 装{d} / 差{d} / 渲{d} us", .{ self.stat.prof_build_ns / 1000, self.stat.prof_quads_ns / 1000, self.stat.prof_diff_ns / 1000, self.stat.prof_render_ns / 1000 });
        const panel = try sc.box(card, .{
            .axis = .column,
            .gap = 5 * s,
            .pad = .{ 12 * s, 10 * s, 12 * s, 10 * s },
            .cross_align = .start,
        }, th.bar, 10 * s);
        _ = try sc.label(panel, .{}, self.L("帧统计 · 上一帧", "Frame stats · last frame"), m.size_caption * s, ink_dim, 400, false);
        _ = try sc.label(panel, .{}, line_a, m.size_caption * s, ink, 400, false);
        _ = try sc.label(panel, .{}, line_b, m.size_caption * s, ink, 400, false);
        _ = try sc.label(panel, .{}, line_c, m.size_caption * s, ink, 400, false);
        _ = try sc.label(panel, .{}, line_d, m.size_caption * s, ink_dim, 400, false);
        // 面板之后留一根弹簧：把卡片剩余高度吃掉，面板本身紧跟在按钮下面
        _ = try sc.spacer(card, 1);
    }

    /// 一条 text 节点 + runs 的行内富文本示例。
    /// 文字和 runs 一起在帧 arena 里拼（runs 是按字节偏移的，必须按 from 升序、互不重叠）。
    /// 宽度写死 320，让"窄宽度折行"这条验收在默认窗口尺寸下就能看见。
    fn buildRichDemo(self: *App, sc: *scene.Scene, card: *scene.Node, s: f32, m: anytype) !void {
        const th = self.cfg.theme;
        const Parts = [_]struct { t: []const u8, style: rich.Style }{
            .{ .t = self.L("行内富文本：普通文字、", "Inline rich text: plain, "), .style = .{} },
            .{ .t = " inline code ", .style = .{ .bg = .{ 0.17, 0.21, 0.27, 1 }, .color = .{ 0.72, 0.82, 0.95, 1 } } },
            .{ .t = self.L("、", ", "), .style = .{} },
            .{ .t = self.L("加粗强调", "bold emphasis"), .style = .{ .weight = 700 } },
            .{ .t = self.L(" 和 ", " and "), .style = .{} },
            .{ .t = self.L("链接", "a link"), .style = .{ .color = .{ 0.45, 0.68, 1, 1 }, .underline = true } },
            .{ .t = self.L("，同一个节点里混排，窄宽度折行时整行共用一条基线。", ", mixed in one node; on a narrow width every wrapped line shares one baseline."), .style = .{} },
        };
        var total: usize = 0;
        for (Parts) |p| total += p.t.len;
        const txt = try sc.arena.alloc(u8, total);
        const runs = try sc.arena.alloc(rich.Run, Parts.len);
        var off: usize = 0;
        for (Parts, 0..) |p, k| {
            @memcpy(txt[off .. off + p.t.len], p.t);
            runs[k] = .{ .from = off, .to = off + p.t.len, .style = p.style };
            off += p.t.len;
        }
        _ = try sc.richLabel(card, .{ .width = 320 * s }, txt, m.size_body * s, th.ink, 400, runs, true);
    }

    /// 多行绘制：按视觉行铺，每行一个 row。超过 edit_max_rows 只画
    /// 「光标所在的那一窗」（等价于把内容滚到光标行）。不做横向滚动 ——
    /// 软换行已经把每行压进可用宽度里了。
    fn buildEditMultiline(self: *App, sc: *scene.Scene, card: *scene.Node, s: f32, m: anytype, refs: *ViewRefs) !void {
        const th = self.cfg.theme;
        const accent = if (self.accent_swap) th.accent_alt else th.accent;
        const ink = th.ink;
        const ink_faint = th.ink_faint;
        const t = if (self.text) |*tt| tt else return;
        const esize = m.size_row * s;
        const pad = m.edit_pad * s;
        const avail_w = @max(8 * s, self.edit_avail - pad * 2);
        // 焦点在外部输入框时，框架这颗 demo 输入框按"没聚焦"画（不画光标/选区/组合串）
        const own = self.editFocusOwn();

        // 量字上下文刷到字段上：上下键（在 wndProc 里）也要用它，而那里拿不到 m/s
        self.edit_mctx = .{ .t = t, .size = esize, .weight = 400 };
        self.edit_mx_w = avail_w;

        // 回抽：这一整段原本是 120 行手搓建树，现在收进 widgets.TextArea；
        // 这里只剩「把 App 的状态喂进去 + 把要用的几何收回来」。
        const res = try (widgets.TextArea{
            .id = sid_edit,
            .editor = &self.editor,
            .text = t,
            .style = .{
                .bg = th.input_bg,
                .bg_focus = th.input_focus,
                .edge = th.border,
                .edge_focus = accent,
                .radius = m.edit_radius,
                .pad_x = m.edit_pad,
                .pad_y = 4,
                .font_size = m.size_row,
                .weight = 400,
                .fg = ink,
                .placeholder_color = ink_faint,
                .sel_bg = th.sel_bg,
                .caret = accent,
                .caret_w = m.caret_w,
                .caret_h = m.caret_h,
            },
            .placeholder = self.L("点这里开始输入…", "Type here…"),
            .focused = own,
            .caret_visible = self.caret_on or self.ime_state.composing,
            // 自写输入法模式下，框里显示的是拼音（还没有上屏的字）
            .ime = if (self.own_ime) self.pin[0..self.pin_len] else self.ime_comp[0..self.ime_comp_len],
            .avail_w = avail_w,
            .max_rows = edit_max_rows,
            .min_h = m.edit_h,
            .key_base = key_edit_line_base,
        }).draw(sc, card, s);

        refs.edit_box = res.node;
        // 第二十三批：自写输入法模式 —— 拼音有内容时在输入框正下方挂一条候选条。
        // 布局是列容器，紧跟其后自然是"框下面"；不另算坐标。
        if (self.own_ime and self.pin_len > 0 and self.sug_n > 0) {
            _ = try (widgets.candidates.Bar{
                .id_base = sug_base,
                .items = self.sug_items[0..self.sug_n],
                .sel = self.sug_sel,
                .numbered = true,
            }).draw(sc, card, s);
        }
        // 记给下一帧的点击换算与 IME 定位用（和 edit_avail 同一条口径）
        self.edit_start_row = res.start_row;
        self.edit_lh = res.line_h;
    }

    // ---- 浮层：tooltip + 顶栏菜单 ----
    /// 浮层外框：比卡片底色提亮一档做 1px 边，内层再回落一档。
    /// 这版没有描边/阴影管线，靠"两层 SDF 圆角叠放"造出层级感。
    fn popup(self: *App, sc: *scene.Scene, x: f32, y: f32, w: f32, h: f32, s: f32, fill: [4]f32, border: [4]f32) !*scene.Node {
        const none = [4]f32{ 0, 0, 0, 0 };
        // 影子：独立一层，先加在下。整张软影贴图拉成面板外扩 16px 的大小，
        // 顶点色染成黑色（RGB 乘 0，alpha 乘进贴图），一次 Draw 都不用多
        const pad = 16 * s;
        const sh = try sc.layer(x - pad, y - pad * 0.6, w + 2 * pad, h + pad * 1.6, none, 0);
        const sq = try sc.image(sh, .{ .width = w + 2 * pad, .height = h + pad * 1.6 }, .{ self.shadow.u0, self.shadow.v0, self.shadow.u1, self.shadow.v1 });
        sq.color = .{ 0, 0, 0, 0.55 };

        const outer = try sc.layer(x, y, w, h, border, 9 * s);
        outer.box.style.pad = .{ s, s, s, s };
        outer.box.style.gap = 0;
        return try sc.box(outer, .{
            .width = w - 2 * s,
            .height = h - 2 * s,
        }, fill, 8 * s);
    }
    /// 浮层是独立的一棵树：按 solveRoot 之后的锚点矩形定位，画在所有普通节点之上。
    /// 加入顺序 = z 序，所以先建 tooltip、后建菜单，菜单压 tooltip。
    fn buildOverlays(self: *App, sc: *scene.Scene, s: f32, refs: *ViewRefs) !void {
        const th = self.cfg.theme;
        const m = self.cfg.metrics;
        const ink = th.ink;
        const ink_dim = th.ink_dim;
        const ink_faint = th.ink_faint;
        const none = [4]f32{ 0, 0, 0, 0 };
        const cw: f32 = @floatFromInt(self.size[0]);
        const ch: f32 = @floatFromInt(self.size[1]);

        if (!self.menu_open) {
            if (self.hover) |hid| {
                if (hid >= sid_row_base and hid < sid_row_base + @as(u32, @intCast(row_count))) {
                    if (refs.hover_row != null and refs.list != null) {
                        const idx: usize = hid - sid_row_base;
                        const hint = if (self.ui.ui_lang_en)
                            try std.fmt.allocPrint(sc.arena, "{s} · click to swap the accent color", .{row_labels_en[idx]})
                        else
                            try std.fmt.allocPrint(sc.arena, "{s} · 点击可切换强调色", .{row_labels[idx]});
                        // 回抽：原来这段是 App.popup() 手搓的，现在换成 widgets.Tooltip。
                        // 唯一外观差异：不画软阴影（阴影贴图是 App 的资源，控件不持有）。
                        const tip = widgets.Tooltip{
                            .text = hint,
                            .style = .{
                                .bg = th.row_hover,
                                .edge = th.border,
                                .font_size = m.size_caption,
                                .radius = 8,
                            },
                        };
                        const sz = tip.measure(sc, s);
                        // 锚点用行节点的布局矩形，再减掉列表的滚动偏移 → 屏幕坐标
                        const base = refs.hover_row.?.box.rect;
                        const sy = refs.list.?.scroll_y;
                        const r = widgets.tooltip.place(base.x, base.y - sy, base.w, base.h, sz[0], sz[1], cw, ch, tip.style, s);
                        _ = try tip.drawAt(sc, s, r);
                    }
                }
            }
        }

        if (self.menu_open) {
            if (refs.menu_btn) |mb| {
                const b = mb.box.rect;
                const pad = 5 * s;
                const item_h = 34 * s;
                const gapv = 2 * s;
                const menu_w = 190 * s;
                const n: f32 = @floatFromInt(menu_items.len);
                const inner_h = pad * 2 + item_h * n + gapv * (n - 1);
                // 右边缘跟按钮齐平，往下展开；贴右边时夹一下就够
                const mx = @max(8 * s, b.x + b.w - menu_w);
                const my = b.y + b.h + 6 * s;
                const panel = try self.popup(sc, mx, my, menu_w, inner_h + 2 * s, s, elevate(th.card, 0.05), th.border);
                // 底板也给个 id：点在菜单的缝里不会穿透到下面的行
                panel.hit_id = sid_menu_bg;
                panel.box.style.pad = .{ pad, pad, pad, pad };
                panel.box.style.gap = gapv;
                panel.box.style.cross_align = .stretch;
                for (menu_items, 0..) |it, i| {
                    const id = sid_menu_item_base + @as(u32, @intCast(i));
                    const hot = (self.hover == id or self.pressed == id);
                    const row = try sc.box(panel, .{
                        .axis = .row,
                        .height = item_h,
                        .pad = .{ 10 * s, 0, 10 * s, 0 },
                        .cross_align = .center,
                    }, if (hot) th.row_hover else none, 6 * s);
                    row.hit_id = id;
                    _ = try sc.label(row, .{}, it, m.size_row * s, ink, 400, false);
                }
            }
        }

        // 右键菜单：压在顶栏菜单之上（后加 = 更上层），锚点就是按下右键的那个点
        if (self.ctx_open) {
            const pad = 4 * s;
            const item_h = 30 * s;
            const gapv = 2 * s;
            const menu_w = 178 * s;
            const n: f32 = @floatFromInt(ctx_items.len);
            const inner_h = pad * 2 + item_h * n + gapv * (n - 1);
            // 贴边夹紧时要连"边框 + 影子外扩"一起算，否则影子会被窗口右边切掉
            const box_w = menu_w + 34 * s;
            const box_h = inner_h + 28 * s;
            var mx = self.ctx_pos[0];
            var my = self.ctx_pos[1];
            if (mx + box_w > cw) mx = cw - box_w;
            if (my + box_h > ch) my = ch - box_h;
            mx = @max(8 * s, mx);
            my = @max(8 * s, my);
            const panel = try self.popup(sc, mx, my, menu_w, inner_h + 2 * s, s, elevate(th.card, 0.05), th.border);
            // 底板也带 id：点在菜单的缝里或禁用的项上，命中会落到这里，不会穿透到输入框
            panel.hit_id = sid_ctx_bg;
            panel.box.style.pad = .{ pad, pad, pad, pad };
            panel.box.style.gap = gapv;
            panel.box.style.cross_align = .stretch;
            for (ctx_items, 0..) |it, i| {
                const enabled = self.ctx_en[i];
                const id = sid_ctx_item_base + @as(u32, @intCast(i));
                const hot = enabled and (self.hover == id or self.pressed == id);
                const row = try sc.box(panel, .{
                    .axis = .row,
                    .height = item_h,
                    .pad = .{ 10 * s, 0, 10 * s, 0 },
                    .gap = 6 * s,
                    .cross_align = .center,
                }, if (hot) th.row_hover else none, 6 * s);
                if (enabled) row.hit_id = id;
                _ = try sc.label(row, .{}, it, m.size_row * s, if (enabled) ink else ink_faint, 400, false);
                _ = try sc.spacer(row, 1);
                _ = try sc.label(row, .{}, ctx_keys[i], m.size_caption * s, if (enabled) ink_dim else ink_faint, 400, false);
            }
        }
    }

    // ---- 剪贴板与右键菜单：快捷键、菜单项共用同一份实现 ----

    // ---- 外部视图的编辑内核绑定与输入路由 ----

    /// 已绑定的外部编辑器（没绑过返回 null）
    fn extEditor(self: *App, id: u32) ?*text_edit.Editor {
        for (self.ext_ids, 0..) |sid, i| {
            if (sid == id) return &self.ext_editors[i];
        }
        return null;
    }

    /// 给外部 hit_id 领一个编辑内核：惰性创建，槽满返回 null（**并打一行日志**——
    /// 静默返回 null 会变成"输入框画着，敲字不进"，那种缺陷查一天）。
    /// 同一个 id 重复绑定返回同一个实例（文本保留）。
    fn extBind(self: *App, id: u32) ?*text_edit.Editor {
        if (id == 0) return null; // 0 不是合法 hit_id，留作空槽标记
        if (self.extEditor(id)) |e| return e;
        for (self.ext_ids, 0..) |sid, i| {
            if (sid == 0) {
                self.ext_editors[i] = .{}; // 新槽从空文本开始，别继承上一个用过的内容
                self.ext_ids[i] = id;
                return &self.ext_editors[i];
            }
        }
        // 满了：只对"同一个 id"打一次，免得调用方每帧绑一次把日志刷爆
        if (self.ext_full_logged != id) {
            self.ext_full_logged = id;
            std.debug.print("[edit] 外部输入框槽位已满（{d}/{d}），id={d} 绑定失败——它现在敲字不会进\n", .{ ext_edit_slots, ext_edit_slots, id });
        }
        return null;
    }

    /// 当前接收字符 / IME / 剪贴板 / 编辑键的那个编辑器。
    /// 所有"输入落到哪"的地方都必须走这里，不能直接摸 `self.editor`。
    fn activeEditor(self: *App) *text_edit.Editor {
        if (self.edit_target) |t| {
            if (self.extEditor(t)) |e| return e;
        }
        return &self.editor;
    }

    /// 框架内建输入框是不是那个在编辑的目标（画画的时候用它决定要不要画光标）。
    /// 外部接管焦点时框架不许在 demo 输入框里画光标/选区/组合串。
    fn editFocusOwn(self: *App) bool {
        return self.edit_focus and self.edit_target == null;
    }

    /// 编辑焦点开/关，顺带管光标闪烁的定时器：**只在编辑态才开**，
    /// 退出编辑/失焦就 KillTimer —— 静止时窗口里连一个 530ms 的计时器都不留
    fn setEditFocus(self: *App, on: bool) void {
        // 退出编辑：外部目标的绑定目标一并还回去，免得"没在编辑了但路由还指着外面"
        if (!on) self.edit_target = null;
        if (self.edit_focus == on) return;
        self.edit_focus = on;
        self.caret_on = true;
        if (on) {
            if (self.caret_timer_id == 0) {
                self.caret_timer_id = win32.SetTimer(self.win.hwnd, 0, caret_blink_ms, null);
                std.debug.print("[caret] timer on id={d}\n", .{self.caret_timer_id});
            }
        } else if (self.caret_timer_id != 0) {
            _ = win32.KillTimer(self.win.hwnd, self.caret_timer_id);
            self.caret_timer_id = 0;
            std.debug.print("[caret] timer off\n", .{});
        }
        self.needs_frame = true;
    }

    // ---- IME 时序的单一入口 ----
    // 真 WM_IME_* 消息和 F9 演练走同一批函数：验收时看到的组合态、滚动、上屏，
    // 和输入法真来时是同一条代码路径（差别只在"串从哪来"）。
    fn imeStart(self: *App) void {
        // 组合开始前先按 Win32 的规矩删掉选区（否则拼音会插在选区中间）
        self.activeEditor().deleteSelection();
        self.ime_comp_len = 0;
        self.ime_state.start();
        // 位置必须现在就报：等到 COMPOSITION 才报，微软拼音第一下会弹在 (0,0)
        self.placeIme(self.win.hwnd);
        self.needs_frame = true;
    }

    fn imeCompose(self: *App, s: []const u8) void {
        const n = @min(s.len, self.ime_comp.len);
        @memcpy(self.ime_comp[0..n], s[0..n]);
        self.ime_comp_len = n;
        self.placeIme(self.win.hwnd);
        self.needs_frame = true;
    }

    /// 上屏。`s.len == 0` 也照样走一遍：要把 commit 的"没插进去就不抑制"路径跑掉
    fn imeResult(self: *App, s: []const u8) void {
        const written = self.activeEditor().insert(s);
        self.ime_state.commit(written);
        self.ime_comp_len = 0;
        self.needs_frame = true;
        std.debug.print("[ime] commit {d} B（入框 {d}）\n", .{ s.len, written });
    }

    fn imeEnd(self: *App) void {
        self.ime_comp_len = 0;
        self.ime_state.end();
        self.needs_frame = true;
    }

    fn imeCancel(self: *App) void {
        self.ime_comp_len = 0;
        self.ime_state.cancel();
        self.needs_frame = true;
    }

    // ---- 第二十三批：自写输入法（拼音 → 候选条 → 上屏）----
    //
    // `ZFLY_OWN_IME=1` 时创建窗口后 `ImmAssociateContext(hwnd, null)` 摘掉系统 IME，
    // 字母就不再变成组合串，而是进 `pin`。候选默认来自下面的演示小字典；
    // 产品要用自己的词库就 `app.setOwnImeEngine(...)` 换掉——框架只认回调，不认字典。

    /// 候选来源：写进 out 的切片必须活到下一次 lookup（框架只借不拷）
    pub const OwnImeEngine = struct {
        ctx: ?*anyopaque = null,
        /// 返回候选个数（<= out.len）
        lookup: *const fn (ctx: ?*anyopaque, pin: []const u8, out: []const []const u8) usize,
        /// 上屏回调（可空）：产品要记词频/切词时用
        on_commit: ?*const fn (ctx: ?*anyopaque, pin: []const u8, word: []const u8) void = null,
    };

    /// 挂自己的输入法引擎（null = 退回演示字典）
    pub fn setOwnImeEngine(self: *App, e: ?OwnImeEngine) void {
        self.own_engine = e;
    }

    /// 演示字典：前缀 → 候选（`|` 分隔）
    const own_dict = [_]struct { pin: []const u8, cands: []const u8 }{
        .{ .pin = "ni", .cands = "你|尼|泥|拟|妮" },
        .{ .pin = "nihao", .cands = "你好|你号|尼豪" },
        .{ .pin = "hao", .cands = "好|号|毫|豪|耗" },
        .{ .pin = "shi", .cands = "是|时|事|十|市" },
        .{ .pin = "ma", .cands = "吗|妈|马|码|骂" },
    };

    fn ownLookup(self: *App) void {
        self.sug_n = 0;
        self.sug_sel = 0;
        const key = self.pin[0..self.pin_len];
        var items: [8][]const u8 = undefined;
        if (self.own_engine) |e| {
            self.sug_n = @min(e.lookup(e.ctx, key, &items), items.len);
            for (0..self.sug_n) |i| self.sug_items[i] = items[i];
            return;
        }
        for (own_dict) |d| {
            if (!std.mem.eql(u8, d.pin, key)) continue;
            var it = std.mem.splitScalar(u8, d.cands, '|');
            while (it.next()) |w| {
                if (self.sug_n >= self.sug_items.len) break;
                self.sug_items[self.sug_n] = w; // 字面量，活到进程结束
                self.sug_n += 1;
            }
            break;
        }
    }

    fn ownPick(self: *App, i: usize) void {
        if (i >= self.sug_n) return;
        const word = self.sug_items[i];
        const pin = self.pin[0..self.pin_len];
        const written = self.activeEditor().insert(word);
        if (self.own_engine) |e| if (e.on_commit) |f| f(e.ctx, pin, word);
        self.pin_len = 0;
        self.sug_n = 0;
        self.sug_sel = 0;
        self.needs_frame = true;
        std.debug.print("[own-ime] 上屏 {s}（{d} B）\n", .{ word, written });
    }

    /// 返回 true = 这个字符被自写输入法吃掉了（不要再进 Editor）
    fn ownImeChar(self: *App, cp: u32) bool {
        // 退格：删拼音（还没上屏的字不影响文档）
        if (cp == 8) {
            if (self.pin_len == 0) return false;
            self.pin_len -= 1;
            self.ownLookup();
            self.needs_frame = true;
            return true;
        }
        // 数字 1–9：直选第几个
        if (cp >= '1' and cp <= '9') {
            const i: usize = @intCast(cp - '1');
            if (i < self.sug_n) {
                self.ownPick(i);
                return true;
            }
            return false;
        }
        // 空格：选当前高亮那个
        if (cp == ' ') {
            if (self.sug_n == 0) return false;
            self.ownPick(self.sug_sel);
            return true;
        }
        // 小写字母：进拼音
        if ((cp >= 'a' and cp <= 'z') or (cp >= 'A' and cp <= 'Z')) {
            if (self.pin_len >= self.pin.len) return true;
            self.pin[self.pin_len] = @intCast(if (cp <= 'Z') cp + 32 else cp);
            self.pin_len += 1;
            self.ownLookup();
            self.needs_frame = true;
            return true;
        }
        return false;
    }

    /// F9：走一遍完整合成时序（逐字 → 上屏）。不依赖任何输入法，
    /// 也不需要真 HIMC —— `compString()` 在这台机器上恒返回 0（`ImmGetContext` 拿不到上下文）
    fn startImeDemo(self: *App) void {
        if (self.ui.ime_probe_step != 0) return;
        self.ui.ime_probe_step = 1;
        self.imeStart();
        self.imeCompose(ime_probe_seq[0]);
        _ = win32.SetTimer(self.win.hwnd, ime_probe_timer_id, ime_probe_step_ms, null);
        std.debug.print("[demo-ime] 开始：逐字合成，末拍上屏\n", .{});
    }

    fn advanceImeDemo(self: *App) void {
        if (self.ui.ime_probe_step == 0) return;
        self.ui.ime_probe_step += 1;
        if (self.ui.ime_probe_step <= ime_probe_seq.len) {
            self.imeCompose(ime_probe_seq[self.ui.ime_probe_step - 1]);
            return;
        }
        // 末拍：定稿上屏，然后收计时器
        self.imeResult("你好");
        self.imeEnd();
        self.ui.ime_probe_step = 0;
        _ = win32.KillTimer(self.win.hwnd, ime_probe_timer_id);
        std.debug.print("[demo-ime] 上屏完成\n", .{});
    }

    fn stopImeDemo(self: *App, commit: bool) void {
        if (self.ui.ime_probe_step == 0) return;
        self.ui.ime_probe_step = 0;
        _ = win32.KillTimer(self.win.hwnd, ime_probe_timer_id);
        if (commit) {
            self.imeResult(self.ime_comp[0..self.ime_comp_len]);
            self.imeEnd();
        } else {
            self.imeCancel();
        }
        std.debug.print("[demo-ime] {s}\n", .{if (commit) "收尾上屏" else "取消"});
    }

    /// 侧栏列表的竖条几何（和 buildView 里那根同参数；只算不画）。
    /// 拖滑块 / 点轨道的换算全交给 `offsetAt` / `pageTo`，别再自己拿
    /// `(y-grab)/track` 算一遍 —— 手算那版不认 bias，配置一改就跟滑块对不上。
    fn sidebarBar(self: *App) widgets.scrollbar.Bar {
        const ss = self.cfg.scroll;
        return .{
            .track_h = self.sb_view_h,
            .view = self.sb_view_h,
            .content = self.sb_view_h + self.sb_max_scroll,
            .offset = self.scroll,
            .axis = .vertical,
            .bias = ss.bias,
            .style = .{
                .track_w = ss.width,
                .thumb_w = ss.width,
                .radius = ss.radius,
                .min_len = ss.min_thumb,
                .flush = true,
            },
        };
    }

    /// 把鼠标 y 换成侧栏滚动量（`drag_grab` 是按下时相对滑块顶的偏移）
    fn scrollSidebar(self: *App, y: f32) void {
        if (self.sb_track[3] <= 0) return;
        self.scroll = self.sidebarBar().offsetAt(self.scale, y - self.sb_track[1] - self.drag_grab);
        // 滚动 = 视口内每个像素都换位置，partial 只刷脏区会留旧像素
        self.force_full = true;
    }

    /// 任务栏缩略图按钮的验收钩子（`ZFLY_DEMO_THUMB=1`）：挂两个按钮，点击打到 stderr。
    /// 图标用系统默认应用图标——重点是"按钮出现 + 点击能回到窗口"，不是图标好不好看。
    ///
    /// **什么时候调**：窗口显示之后（`win.show()` 之后）。任务栏按钮还不存在时调
    /// `ThumbBarAddButtons` 会拿到 S_OK 但什么也不显示——这是真机踩到的坑。
    fn installThumbButtons(self: *App) void {
        const ico = icon.systemDefault();
        const h = if (ico) |s| (s.small orelse s.big) else null;
        var btns = [_]taskbar_mod.ThumbButton{ .{}, .{} };
        btns[0].i_id = 1;
        btns[0].h_icon = h;
        btns[0].dw_mask = taskbar_mod.THB_ICON;
        taskbar_mod.setTip(&btns[0], "上一个");
        btns[1].i_id = 2;
        btns[1].h_icon = h;
        btns[1].dw_mask = taskbar_mod.THB_ICON;
        taskbar_mod.setTip(&btns[1], "下一个");
        const ok = self.setThumbButtons(&btns);
        std.debug.print("[demo] 缩略图按钮钩子已开 ok={} 图标={}\n", .{ ok, h != null });
    }

    /// 建三个旁路 Text 实例（共用同一张图集和后端，各自一套字形缓存）：
    ///   0 = P1 之前：恒等覆盖率表（这一批改动之前的样子）
    ///   1 = P1：gamma 2.0，暗底亮字把边缘压暗
    ///   2 = P2：gamma 2.0 + 4x 场软膨胀（`ZFLY_TEXT_DILATE` 可调，默认 0.45）
    /// 第四个槽位留给 P3（换 DirectWrite 光栅器），这轮不建。
    fn initTextVariants(self: *App, backing: std.mem.Allocator, sheet: *atlas.Sheet) !void {
        // 幂等：懒建路径可能被反复调（上一轮建到一半失败再试），已建好的不再动。
        if (self.tv[0] != null) return;
        const bk = &(self.backend orelse return error.NoBackend);
        self.tv[0] = try text_mod.Text.init(backing, sheet, bk);
        errdefer self.tv[0] = null;
        self.tv[1] = try text_mod.Text.init(backing, sheet, bk);
        errdefer self.tv[1] = null;
        self.tv[2] = try text_mod.Text.init(backing, sheet, bk);
        self.tv[3] = try text_mod.Text.init(backing, sheet, bk);
        self.tv[0].?.setGamma(1.0);
        self.tv[1].?.setGamma(2.0);
        self.tv[2].?.setGamma(2.0);
        // P3：未 hinting 轮廓自绘（不吃 GDI 的 grid-fit，也没有 0..64 量化）
        self.tv[3].?.setGamma(2.0);
        self.tv[3].?.setRaster(.outline);

        var t: f32 = 0.45;
        var buf: [16]u16 = undefined;
        const n = win32.GetEnvironmentVariableW(@ptrCast(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_TEXT_DILATE")), &buf, buf.len);
        if (n > 0 and n < buf.len) {
            var utf8: [32]u8 = undefined;
            if (std.unicode.utf16LeToUtf8(&utf8, buf[0..n])) |len| {
                if (std.fmt.parseFloat(f32, utf8[0..len])) |v| t = v else |_| {}
            } else |_| {}
        }
        self.tv[2].?.setDilate(t);

        // P3 的字干加粗：动几何（沿外法线外扩），而不是抬 alpha
        var ex: f32 = 0.16;
        var buf3: [16]u16 = undefined;
        const n3 = win32.GetEnvironmentVariableW(@ptrCast(std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_TEXT_EXPAND")), &buf3, buf3.len);
        if (n3 > 0 and n3 < buf3.len) {
            var utf8: [32]u8 = undefined;
            if (std.unicode.utf16LeToUtf8(&utf8, buf3[0..n3])) |len| {
                if (std.fmt.parseFloat(f32, utf8[0..len])) |v| ex = v else |_| {}
            } else |_| {}
        }
        self.tv[3].?.setExpand(ex);
        std.debug.print("[demo] 文字对比就绪：P1前(恒等) / P1(gamma 2.0) / P2(gamma 2.0 + 膨胀 {d:.2})\n", .{t});
    }

    /// 收到 WM_DROPFILES。只留第一个路径打一行日志（够验收），
    /// 真正要处理多文件的消费方在 `Event.drop` 里自己遍历。
    fn onDrop(self: *App, h: std.os.windows.HANDLE) void {
        const n = drop.count(h);
        var buf: [260]u8 = undefined;
        const first: []const u8 = if (n > 0) (drop.path(h, 0, &buf) orelse "") else "";
        std.debug.print("[drop] n={d} first={s}\n", .{ n, first });
        self.needs_frame = true;
    }

    /// 复制 / 剪切。无选区时什么都不做（单行输入框的老规矩）
    fn clipCopy(self: *App, cut: bool) void {
        const ed = self.activeEditor();
        const r = ed.selection() orelse return;
        const txt = ed.text();
        const ok = clipboard.writeText(self.win.hwnd, txt[r.lo..r.hi]);
        std.debug.print("[clip] {s} {d} B ok={}\n", .{ if (cut) "cut" else "copy", r.hi - r.lo, ok });
        if (cut and ok) ed.deleteSelection();
        self.needs_frame = true;
    }

    fn clipPaste(self: *App) void {
        // 缓冲直接按输入框容量来，读进来的一定放得下
        var tmp: [text_edit.capacity]u8 = undefined;
        const n = clipboard.readText(self.win.hwnd, tmp[0..]);
        if (n == 0) return;
        const wrote = self.activeEditor().insert(tmp[0..n]);
        self.needs_frame = true;
        std.debug.print("[clip] paste {d} B（入框 {d}）\n", .{ n, wrote });
    }

    /// 右键命中输入框：在该点打开菜单，可用性就地判一次（复制/剪切看选区，粘贴看剪贴板）
    fn openCtx(self: *App, x: f32, y: f32) void {
        var tmp: [text_edit.capacity]u8 = undefined;
        const has_sel = self.activeEditor().selection() != null;
        self.ctx_pos = .{ x, y };
        self.ctx_en = .{ has_sel, has_sel, clipboard.readText(self.win.hwnd, tmp[0..]) > 0, true };
        self.ctx_open = true;
        self.pressed = null;
        self.menu_open = false;
        self.needs_frame = true;
        std.debug.print("[ctx] open ({d:.0},{d:.0}) en={any}\n", .{ x, y, self.ctx_en });
    }

    fn ctxAction(self: *App, idx: usize) void {
        std.debug.print("[ctx] action={d}\n", .{idx});
        switch (idx) {
            0 => self.clipCopy(true),
            1 => self.clipCopy(false),
            2 => self.clipPaste(),
            3 => {
                self.activeEditor().selectAll();
                self.needs_frame = true;
            },
            else => {},
        }
    }

    fn menuAction(self: *App, idx: usize) void {
        switch (idx) {
            0 => self.accent_swap = !self.accent_swap,
            1 => self.scroll = 0,
            else => {},
        }
        self.needs_frame = true;
        std.debug.print("menu action={d}\n", .{idx});
    }

    /// 抬起鼠标时的分派：先浮层、再普通控件。浮层开着时点外面只关浮层，不穿透。
    fn dispatchUp(self: *App, id: ?u32) void {
        // 第三十一批：点在任何**焦点控件**上，焦点就跟过去——鼠标和键盘是同一套焦点。
        // 环不点亮（那是键盘的提示），但"从这儿按 Tab"必须接着往下走。
        if (id) |i| self.focusFromClick(i);
        // 第二十五批：产品页的侧栏导航 / 表头排序 / 行选中
        if (id) |i| {
            if (self.ui.product_page) {
                if (i >= prod_nav_base and i < prod_nav_base + 6) {
                    self.ui.prod_tab = @intCast(i - prod_nav_base);
                    self.focus = i;
                    self.focus_visible = true;
                    self.needs_frame = true;
                    return;
                }
                if (i >= prod_head_base and i < prod_head_base + 3) {
                    const col: usize = @intCast(i - prod_head_base);
                    if (self.ui.prod_sort) |sv| {
                        self.ui.prod_sort = if (sv.col == col) .{ .col = col, .asc = !sv.asc } else .{ .col = col, .asc = true };
                    } else {
                        self.ui.prod_sort = .{ .col = col, .asc = true };
                    }
                    self.needs_frame = true;
                    return;
                }
                if (i == prod_list_id) {
                    // 点表体空白处（行不够一屏时下面那块）：只把焦点交给整张表，不改选中
                    self.focus = prod_list_id;
                    self.focus_visible = true;
                    self.needs_frame = true;
                    return;
                }
                if (i >= prod_row_base and i < prod_row_base + @as(u32, @intCast(self.ui.prod_n))) {
                    const k: usize = i - prod_row_base;
                    // 虚拟列表的行 id 就是视觉行号（不再走"窗口切片 + off"）
                    if (k < self.ui.prod_n) self.prodSelect(k);
                    self.focus = i;
                    self.focus_visible = true;
                    self.needs_frame = true;
                    return;
                }
            }
        }
        // 第二十三批：候选条命中（自写输入法）——点哪个就上屏哪个
        if (id) |i| {
            if (self.own_ime and i >= sug_base and i < sug_base + @as(u32, @intCast(self.sug_n))) {
                self.ownPick(i - sug_base);
                return;
            }
        }
        // 右键菜单开着：点项就执行，点别处只关菜单——这一下不穿透到底下的输入框
        if (self.ctx_open) {
            if (id) |i| {
                if (i >= sid_ctx_item_base and i < sid_ctx_item_base + @as(u32, @intCast(ctx_items.len))) {
                    self.ctxAction(i - sid_ctx_item_base);
                }
            }
            self.ctx_open = false;
            self.hover = null;
            self.pressed = null;
            self.needs_frame = true;
            return;
        }
        if (id) |i| {
            // 先问外部一句。外部节点用自己编的 id 段，认了就返回 true 吞掉。
            if (self.hookEvent(.{ .click = i })) return;
            // 窗口三按钮优先：它们不属于任何浮层，也不该被菜单的"点外面就关"吞掉
            if (i >= sid_tb_btn_base and i < sid_tb_btn_base + 3) {
                self.windowCmd(i - sid_tb_btn_base);
                return;
            }
            if (i == sid_menu_btn) {
                self.menu_open = !self.menu_open;
                self.hover = i;
                self.needs_frame = true;
                return;
            }
            // 产品页分隔线同理
            if (self.ui.product_page and i >= prod_div_base and i < prod_div_base + 3) return;
            if (self.ui.product_page and (i == prod_sb_track_id or i == prod_sb_thumb_id)) return;
            // 滚动条：拖/点已经在按下与移动里处理完了，抬起不再当"点内容"
            if (i == sid_scroll_thumb or i == sid_scroll_track) return;
        }
        if (self.menu_open) {
            if (id) |i| {
                if (i >= sid_menu_item_base and i < sid_menu_item_base + @as(u32, @intCast(menu_items.len))) {
                    self.menuAction(i - sid_menu_item_base);
                }
            }
            self.menu_open = false;
            self.hover = id; // 光标还在原地，让 hover 立刻跟着重算
            self.needs_frame = true;
            return;
        }
        if (id) |i| {
            if (i >= sid_row_base and i < sid_row_base + @as(u32, @intCast(row_count))) {
                self.focus = i;
                // 键盘点选：焦点环要画（与鼠标点选相反）
                self.focus_visible = true;
                self.focus_reveal = true;
            }
            self.accent_swap = !self.accent_swap;
            self.needs_frame = true;
            std.debug.print("click accent_swap={}\n", .{self.accent_swap});
        }
    }

    // ---- 自绘标题栏：几何与命中 ----

    /// 第 idx 个窗口按钮的客户区矩形（设备像素，贴右上角）：0 最小化 / 1 最大化 / 2 关闭
    fn tbButtonRect(self: *App, idx: u32) [4]f32 {
        const s = self.scale;
        const bw = self.cfg.metrics.tb_btn_w * s;
        const bh = self.cfg.metrics.titlebar_h * s;
        const cw: f32 = @floatFromInt(self.size[0]);
        const k: f32 = @floatFromInt(3 - idx);
        const x = cw - bw * k;
        return .{ x, 0, x + bw, bh };
    }

    fn windowCmd(self: *App, idx: u32) void {
        switch (idx) {
            0 => self.win.minimize(),
            1 => self.win.toggleMaximize(),
            else => self.win.close(),
        }
    }

    /// 客户区吃满整个窗口（caption 被 WM_NCCALCSIZE 抹掉）之后的命中测试。
    /// 系统原本靠非客户区提供的三样东西现在都得自己补：拉伸边、可拖动区、按钮区。
    fn hitNonClient(self: *App, hwnd: win32.HWND, l_param: win32.LPARAM) win32.LRESULT {
        const lx: i16 = @truncate(l_param & 0xffff);
        const ly: i16 = @truncate((l_param >> 16) & 0xffff);
        var pt = win32.POINT{ .x = lx, .y = ly };
        _ = win32.ScreenToClient(hwnd, &pt);

        const w: i32 = @intCast(self.size[0]);
        const h: i32 = @intCast(self.size[1]);
        const f = self.frame_px;
        if (!self.maximized and f > 0) {
            const near_l = pt.x < f;
            const near_r = pt.x >= w - f;
            const near_t = pt.y < f;
            const near_b = pt.y >= h - f;
            if (near_t and near_l) return win32.HTTOPLEFT;
            if (near_t and near_r) return win32.HTTOPRIGHT;
            if (near_b and near_l) return win32.HTBOTTOMLEFT;
            if (near_b and near_r) return win32.HTBOTTOMRIGHT;
            if (near_l) return win32.HTLEFT;
            if (near_r) return win32.HTRIGHT;
            if (near_t) return win32.HTTOP;
            if (near_b) return win32.HTBOTTOM;
        }

        const s = self.scale;
        const tb_h: i32 = @intFromFloat(@round(self.cfg.metrics.titlebar_h * s));
        if (pt.y >= 0 and pt.y < tb_h and pt.x >= 0 and pt.x < w) {
            // 三个按钮走客户区分派（自己画 hover、自己响应点击）；
            // 其余标题栏交给 HTCAPTION：拖动、双击最大化、右键系统菜单全部免费继承
            var i: u32 = 0;
            while (i < 3) : (i += 1) {
                const r = self.tbButtonRect(i);
                const fx: f32 = @floatFromInt(pt.x);
                if (fx >= r[0] and fx < r[2]) return win32.HTCLIENT;
            }
            return win32.HTCAPTION;
        }
        return win32.HTCLIENT;
    }

    fn drawFrame(self: *App) void {
        const b = if (self.backend) |*x| x else return;
        // 设备重建失败过：窗口还在，但内容已经画不出来了，别再空转建树
        if (self.gpu_dead) return;
        self.needs_frame = false;
        // 卡死自证的第一个点：进了这一帧却没写下一点，说明卡在 buildView 里
        self.wdStamp("frame_enter");
        // 外部渲染源先把自己那帧画进纹理，本帧再去采样。放最前面有两个原因：
        //   1. 视频纹理的内容本帧就要用；
        //   2. mpv 用完 immediate context 不恢复状态，而 b.render() 开头会把
        //      RT/viewport/blend/input layout/VS/PS 全部重设一遍（backend.zig 的 render），
        //      污染的正好是那些项，顺序对了就不用额外 resync。
        if (self.pre_frame) |h| {
            if (h.f(h.ctx)) self.force_full = true;
        }
        self.arena.beginFrame();
        const list = self.arena.allocator();

        const w: f32 = @floatFromInt(self.size[0]);
        const h: f32 = @floatFromInt(self.size[1]);
        const s = self.scale;
        const txt = if (self.text) |*t| t else return;
        // 帧号给图集的 LRU 用：这一帧碰过的字形，淘汰时一律不动（#25）
        txt.beginFrame();
        for (&self.tv) |*slot| {
            if (slot.*) |*t| t.beginFrame();
        }
        const t0 = win32.nowNs();
        var t_build: u64 = 0;
        var t_quads: u64 = 0;
        var t_diff: u64 = 0;

        var sc = scene.Scene.init(list, txt) catch return;
        sc.box_alpha = std.math.clamp(self.cfg.metrics.panel_opacity, 0, 1);
        var refs = ViewRefs{};
        self.buildView(&sc, s, &refs) catch {
            self.wdStamp("build_fail");
            return;
        };
        self.wdStamp("build_done");
        // 注入点①：框架视图写完、布局之前。加进来的节点参与本帧 layout。
        if (self.view_hook.build) |f| {
            var api = ViewApi{ .host = self, .scene = &sc, .scale = s, .refs = &refs, .client_w = @floatFromInt(self.size[0]), .client_h = @floatFromInt(self.size[1]) };
            f(self.view_hook.ctx, &api);
        }
        const t_view = win32.nowNs();
        // 两趟：普通树先定下来（浮层要读锚点矩形），再建浮层并各自布局
        sc.solveRoot(w, h);
        // 接管模式下 demo 浮层（tooltip / 顶栏菜单 / 输入框右键菜单）全部跳过，
        // 那些是 demo 界面的附属物；产品自己的浮层走下面的 `.overlay` 注入点。
        if (self.view_hook.takeover == null) {
            self.buildOverlays(&sc, s, &refs) catch return;
        }
        // 注入点②：普通树已布局、浮层求解之前。适合按算好的矩形摆自己的浮层。
        if (self.view_hook.overlay) |f| {
            var api = ViewApi{ .host = self, .scene = &sc, .scale = s, .refs = &refs, .client_w = @floatFromInt(self.size[0]), .client_h = @floatFromInt(self.size[1]) };
            f(self.view_hook.ctx, &api);
        }
        sc.solveOverlays(w);
        // 收集 Tab 停靠点：建树顺序就是 Tab 顺序（浮层节点排在后面，自然靠后）。
        self.tab_n = 0;
        {
            const stops = sc.collectTabStops(&self.tab_stops);
            self.tab_n = stops.len;
            // 方向键的空间导航要矩形：布局已经解完，这里顺手存一份，
            // 免得按键时再回头找场景（那时这一帧的 arena 已经没了）
            for (stops, 0..) |id, i| {
                if (sc.findByHit(id)) |node| {
                    const r = node.box.rect;
                    self.tab_rects[i] = .{ r.x, r.y, r.w, r.h };
                    // 无障碍：名字优先用节点自己的文字，没有就往里找第一段文字
                    // （按钮/勾选框的文字都是子节点，容器自己是空的）
                    const label: []const u8 = if (node.text.len > 0) node.text else sc.textInside(r);
                    var k: usize = 0;
                    while (k < label.len and k < 96) : (k += 1) {
                        self.tab_names[i][k] = label[k];
                    }
                    // 不要切在半个 UTF-8 序列上（切了读屏会读到乱码）
                    while (k > 0 and k < label.len and (label[k] & 0xC0) == 0x80) k -= 1;
                    self.tab_name_len[i] = @intCast(k);
                    self.tab_roles[i] = node.role;
                    self.tab_states[i] = node.a11y_state;
                    // 有值的停靠点（输入框）：把当前文字也拷进定长槽（读屏异步来问）
                    self.tab_value_len[i] = 0;
                    if (node.role == uia.ROLE_SYSTEM_TEXT) {
                        const vt = self.editor.text();
                        var m: usize = 0;
                        while (m < vt.len and m < 128) : (m += 1) self.tab_values[i][m] = vt[m];
                        while (m > 0 and m < vt.len and (vt[m] & 0xC0) == 0x80) m -= 1;
                        self.tab_value_len[i] = @intCast(m);
                    }
                } else {
                    self.tab_rects[i] = .{ 0, 0, 0, 0 };
                    self.tab_name_len[i] = 0;
                    self.tab_roles[i] = 0;
                    self.tab_states[i] = 0;
                    self.tab_value_len[i] = 0;
                }
            }
        }
        // 焦点环：所有浮层都有了矩形之后再补一层（outline 语义，不占布局）。
        // 放在这里是因为浮层里的控件（比如 Modal 里的滑块）要到 solveOverlays
        // 之后才有 box.rect，太早查不到。
        self.drawFocusRing(&sc, w, s);
        t_build = win32.nowNs() - t0;
        self.stat.prof_view_ns = t_view - t0;
        self.stat.prof_solve_ns = t_build - self.stat.prof_view_ns;

        // 滚动条几何存下来给鼠标处理用（这时的 rect 是绝对客户区坐标）
        self.sb_view_h = refs.view_h;
        self.sb_max_scroll = refs.max_scroll;
        // 输入框:文本起点 = 容器左边 + 左内边距（不再取某个 label 的 rect,
        // 因为滚动之后最左边那段 label 可能整段被跳过,甚至一个都没有）
        if (refs.edit_box) |n| {
            self.edit_avail = n.box.rect.w;
            self.edit_text_x = n.box.rect.x + self.cfg.metrics.edit_pad * s;
            self.edit_y = n.box.rect.y;
            self.edit_h = n.box.rect.h;
        }
        if (refs.rail) |r| self.sb_track = .{ r.box.rect.x, r.box.rect.y, r.box.rect.w, r.box.rect.h };
        // 产品页表格原点（拖列宽同理）
        if (self.ui.prod_pending) |n| {
            const r = n.box.rect;
            self.ui.prod_rect = .{ r.x, r.y, r.w, r.h };
            self.ui.prod_pending = null;
        }
        // 产品页滚动条轨道（拖滑块要把鼠标 y 换成"相对轨道顶"）
        if (self.ui.prod_sb_pending) |n| {
            const r = n.box.rect;
            self.ui.prod_sb_track_rect = .{ r.x, r.y, r.w, r.h };
            self.ui.prod_sb_pending = null;
        }
        if (refs.thumb) |t| self.sb_thumb = .{ t.box.rect.x, t.box.rect.y, t.box.rect.w, t.box.rect.h };

        // 注入点③：浮层也解算完了，这一刻**所有**节点的 rect 才是最终的。
        // 建在浮层里的东西（比如示例面板自己那根滚动条）只有现在读得到几何。
        if (self.view_hook.after_solve) |f| {
            var api = ViewApi{ .host = self, .scene = &sc, .scale = s, .refs = &refs, .client_w = @floatFromInt(self.size[0]), .client_h = @floatFromInt(self.size[1]) };
            f(self.view_hook.ctx, &api);
        }

        // quad 上限按节点数自适应，但**文字会额外产出大量 quad**：一条 30 字的标签
        // 就是 30 个 quad，一个节点可能是几十个。原来 `nodes * 8` 在文字密集的界面上
        // 会静默丢图元（LuckyFly 的 13 行真数据列表实测：nodes=103 却撞 cap=824）。
        // 改成按需翻倍重来 —— flatten 只是往内存里写，重跑一趟很便宜。
        // 注意后端单帧硬上限仍是 5460，超过那儿的还是会被切掉。
        var quad_cap: usize = @max(768, sc.node_count * 8);
        var quads = list.alloc(Quad, quad_cap) catch return;
        var n: usize = 0;
        sc.flatten(quads, &n);
        while (n >= quad_cap and quad_cap < 16 * 1024) {
            quad_cap *= 2;
            quads = list.alloc(Quad, quad_cap) catch break;
            n = 0;
            sc.flatten(quads, &n);
        }
        // 真撞上限时至少喊一声，别再静默（#24）
        if (n >= quad_cap and !self.stat.quad_capped) {
            self.stat.quad_capped = true;
            std.debug.print("[warn] quad 撞上限 {d}（nodes={d}），有图元被丢弃\n", .{ quad_cap, sc.node_count });
        }

        self.next_snaps.clearRetainingCapacity();
        sc.snapshot(&self.next_snaps, self.backing) catch {};
        t_quads = win32.nowNs() - t0;

        var dirty: DirtySet = .{};
        dirty.reset();
        var changed: u32 = 0;
        var d_added: u32 = 0;
        var d_removed: u32 = 0;
        if (self.force_full or self.frames == 0) {
            dirty.addFull();
            self.force_full = false;
        } else {
            const d = scene.diff(self.prev_snaps.items, self.next_snaps.items);
            changed = d.changed;
            d_added = d.added;
            d_removed = d.removed;
            if (d.full) {
                dirty.addFull();
            } else if (d.changed > 0) {
                dirty = d.dirty;
            }
        }
        // 外部自报的脏矩形并进来（#9）：滚出视口那一带没有图元认领，框架自己算不到，
        // 只有产品侧知道"我把哪条带换了内容"。整屏重绘时 `add` 直接返回，不用特判。
        var ext_used: usize = 0;
        if (self.ext_dirty_n > 0) {
            var ei: usize = 0;
            while (ei < self.ext_dirty_n) : (ei += 1) {
                const e = self.ext_dirty[ei];
                dirty.add(e[0], e[1], e[2], e[3]);
            }
            ext_used = self.ext_dirty_n;
            self.ext_dirty_n = 0;
        }
        // 上一帧缺字的地方这一帧再盖一遍：字是这一帧才烤出来的，
        // 同帧记脏没用（记录发生在 flatten 里，那时候这一帧的字已经画完了）
        var text_recover: usize = 0;
        {
            var ti: usize = 0;
            while (ti < self.stat.text_dirty_prev_n) : (ti += 1) {
                const e = self.stat.text_dirty_prev[ti];
                dirty.add(e[0], e[1], e[2], e[3]);
            }
            text_recover = self.stat.text_dirty_prev_n;
            self.stat.text_dirty_prev_n = 0;
            // 换成本帧新记的（flatten 已经在上面跑完了）
            if (self.text) |*tx| {
                for (tx.takeBudgetDirty()) |e| {
                    if (self.stat.text_dirty_prev_n < self.stat.text_dirty_prev.len) {
                        self.stat.text_dirty_prev[self.stat.text_dirty_prev_n] = e;
                        self.stat.text_dirty_prev_n += 1;
                    }
                }
            }
            // 对比管线各自一套字形缓存，脏矩形与主实例分开收
            for (&self.tv) |*slot| {
                if (slot.*) |*t| {
                    for (t.takeBudgetDirty()) |e| {
                        if (self.stat.text_dirty_prev_n < self.stat.text_dirty_prev.len) {
                            self.stat.text_dirty_prev[self.stat.text_dirty_prev_n] = e;
                            self.stat.text_dirty_prev_n += 1;
                        }
                    }
                }
            }
        }
        t_diff = win32.nowNs() - t0;

        // 快照基线换到这一帧（哪怕这次不出帧，下一帧也要跟当前对齐）
        std.mem.swap(std.ArrayListUnmanaged(scene.Scene.Snap), &self.prev_snaps, &self.next_snaps);
        // 命中表跟着快照换：鼠标事件本来就看的是"上一帧的画面"，两者必须同源（#27）
        self.rebuildHitList();
        if (comptime hit_bench) {
            if (!self.hit_bench_done and self.frames >= 1) {
                self.hit_bench_done = true;
                self.benchHit();
            }
        }

        // 一帧内新烘的字形在此之前都只记账不上传，出帧前一次性提交（#26）。
        // 放在早退之前：本帧不出帧也要让图集和记账保持一致，免得下次画到还没传上去的字。
        if (self.text) |*tx| tx.flushAtlas();
        for (&self.tv) |*slot| {
            if (slot.*) |*t| t.flushAtlas();
        }
        if (self.frames > 0 and dirty.isEmpty() and !b.needsFull()) return;

        const partial = !dirty.full;
        const t_r0 = win32.nowNs();
        // 卡死自证的第二个点：写了 render_enter 却没有 render_done，
        // 说明卡在 backend.render 里面（Present / 驱动层等待都在这段）。
        self.wdStamp("render_enter");
        b.render(quads[0..n], self.cfg.theme.bg, &dirty);
        self.wdStamp("render_done");
        // A/B 自检（`ZFLY_DIRTY_CHECK=1`）：部分重绘这帧存 A，**同一帧里**紧接着整屏再画一遍出 B。
        // 关键教训：第一版是"存 A → 等下一帧整屏重绘 → 比 B"，结果两帧中间只要插进一次
        // 滚轮，画面内容本身就挪了位，差异全落在脏区外，被读成"漏画"，其实是滚动量。
        // 原地重画一遍就没有这个变量：图元完全相同，差异只可能来自"没被脏区盖到"。
        // `=2`（噪声底）：同一画面整屏画两遍，剩下的差异是取整/色彩空间那一层的噪声，
        // 用来给 =1 的 missed 分层——扣掉噪声底还剩下的才是真漏画。
        if (self.stat.dirty_check != 0) {
            const full_dirty = DirtySet{}; // 默认就是 full = true
            if (self.stat.dirty_check == 2) {
                if (dirty.full) {
                    b.probeGrabA(&dirty, @intCast(self.frames + 1));
                    b.render(quads[0..n], self.cfg.theme.bg, &full_dirty);
                    b.probeDiffA();
                }
            } else if (!dirty.full and dirty.count > 0) {
                // 连着放几帧 partial 再去比：残影是"一帧一帧累出来的"，
                // 每帧都比等于每帧都重置，永远看不到累积后的样子。
                // `ZFLY_DIRTY_CHECK_EVERY=N` 改节奏（默认 4）；=1 是逐帧比，
                // 用在"要抓哪一帧开始脏"的时候。
                self.stat.dirty_check_n += 1;
                if (self.stat.dirty_check_n >= self.stat.dirty_check_every) {
                    b.probeGrabA(&dirty, @intCast(self.frames + 1));
                    b.render(quads[0..n], self.cfg.theme.bg, &full_dirty);
                    b.probeDiffA();
                    self.stat.dirty_check_n = 0;
                }
            }
        }
        const t_render = win32.nowNs() - t_r0;

        // 设备丢了（驱动重置 / TDR / 切显卡）：这一帧的内容其实没上屏，
        // 立刻重建整条管线并让下一帧整屏重画。不在这里处理的话，
        // 后面所有 Present 都会一直失败，表现就是"窗口卡在最后一帧"。
        if (b.deviceLost()) {
            self.recoverGpu();
            if (self.gpu_dead) return;
            self.needs_frame = true;
            return;
        }

        self.stat.prof_build_ns = t_build;
        self.stat.prof_quads_ns = t_quads - t_build;
        self.stat.prof_diff_ns = t_diff - t_quads;
        self.stat.prof_render_ns = t_render;
        if (self.stat.bench_on) self.benchRecord(b);

        self.stat.last_changed = changed;
        self.stat.last_quads = n;
        self.frames += 1;
        // 文字烘焙预算用尽的帧：这一帧还有字没烤出来（位置对、像素空），
        // 再要一帧接着烤。每帧至少烤出一个，所以必然收敛；
        // 图集装不下那种（`bake_fail`）不算在内——那再要帧也出不来，会死循环。
        if (self.text) |*tx| {
            if (tx.bakePending()) self.needs_frame = true;
        }
        // 验收：到指定帧伪造"设备已丢失"，把生产代码那条恢复路径原样跑一遍
        if (self.ui.rebuild_at_frame != 0 and self.frames == self.ui.rebuild_at_frame) {
            std.debug.print("[demo] 模拟设备丢失（第 {d} 帧）：走一遍恢复路径\n", .{self.frames});
            b.lost = true;
            self.recoverGpu();
            self.needs_frame = true;
            return;
        }
        // 启动自检①：前 20 帧内，DXGI 的 Present 计数必须等于我们出的帧数。
        // 只挡"Present 没被调用 / 调用被吞 / 提交失败"这一类；画面内容对不对它看不出来
        //（#41 那次 presents 一路递增、画面照样黑）—— 内容由 backend 的读回比对管（坑 52）。
        if (self.frames <= 20) {
            const pc = b.presentCount();
            if (pc != @as(u32, @intCast(self.frames))) {
                std.debug.print("[selfcheck] present 计数不符：frames={d} presents={d}（有帧没真提交？）\n", .{ self.frames, pc });
                self.frames = 21; // 只报一次，别刷屏
            } else if (!self.stat.present_ok_reported) {
                self.stat.present_ok_reported = true;
                std.debug.print("[selfcheck] present ok: frames={d} presents={d}\n", .{ self.frames, pc });
            }
        }
        // 后端还没把整幅画面同步进所有后缓冲（新建 / resize 后的补帧）：
        // 自己再要一帧，别等外部事件（坑 51）
        if (b.needsFull()) self.needs_frame = true;
        if (partial) self.stat.partial_frames += 1 else self.stat.full_frames += 1;

        // ZFLY_DIRTY=1：脏区账本自证（#9）。逐帧打，含每块矩形，
        // 用来判"该脏的那块脏了没有"——比肉眼比两张截图靠谱。
        if (self.stat.dirty_probe) {
            var area: i64 = 0;
            var ri: usize = 0;
            while (ri < dirty.count) : (ri += 1) area += dirty.rects[ri].area();
            const screen_px: i64 = @as(i64, self.size[0]) * @as(i64, self.size[1]);
            const permille: i64 = if (screen_px <= 0) 0 else @divTrunc(area * 1000, screen_px);
            std.debug.print(
                "[dirty] #{d} {s} changed={d} added={d} removed={d} ext={d} rects={d} px={d} screen={d}x{d} pct={d}.{d}\n",
                .{ self.frames, if (partial) "partial" else "full", changed, d_added, d_removed, ext_used, dirty.count, area, self.size[0], self.size[1], @divTrunc(permille, 10), @mod(permille, 10) },
            );
            ri = 0;
            while (ri < dirty.count) : (ri += 1) {
                const r = dirty.rects[ri];
                std.debug.print("    dirty[{d}] {d},{d} {d}x{d}\n", .{ ri, r.x0, r.y0, r.w(), r.h() });
            }
        }

        if (self.frames == 1) {
            // 启动计时：这是"双击 exe 到看得见东西"的程序自证口径。
            // 两段：建窗+初始化（进程创建 → run 入口） / 首帧（run 入口 → present 完成）
            const total = bootElapsedMs();
            const mid = self.boot_run_ms;
            std.debug.print("[boot] 进程创建→首帧上屏 = {d} ms（加载+CRT {d} / 建窗+设备+字体 {d} / 首帧建树+提交+绘制 {d}）\n", .{ total, boot_main_ms, boot_created_ms -% boot_main_ms, total -% mid });
            const sh = txt.sheet;
            std.debug.print("[text] baked {d} glyphs / {d} phase bitmaps, atlas uploads {d} ({d} KB, 字形本身 {d} KB), 图集 {d}/{d} KB ({d}%), 复用 {d} 淘汰 {d} 丢字 {d}\n", .{
                txt.glyphs_baked,        txt.phases_baked,                                                    txt.uploads,
                txt.upload_bytes / 1024, txt.glyph_bytes / 1024,                                              sh.used_px / 1024,
                sh.capacityPx() / 1024,  if (sh.capacityPx() == 0) 0 else sh.used_px * 100 / sh.capacityPx(), sh.reused,
                txt.evicted,             txt.bake_fail,
            });
            // 探针：首批字形烘焙的分段墙钟（只在 ZFLY_BENCH=1 时有数）
            if (txt.bench and txt.tb_phases > 0) {
                const msv = struct {
                    fn f(ns: u64) f64 {
                        return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
                    }
                }.f;
                const per = struct {
                    fn f(ns: u64, cnt: u32) f64 {
                        if (cnt == 0) return 0;
                        return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(cnt)) / 1_000_000.0;
                    }
                }.f;
                std.debug.print("[textbench] 首批 {d} 相位 / {d} 字形：GDI {d:.1} ms（问大小 {d:.1} / 取位图 {d:.1}） / 转换+blit+上传 {d:.1} ms；均每次 {d:.3} ms，GDI 单次最坏 {d:.3} ms\n", .{
                    txt.tb_phases, txt.tb_glyphs, msv(txt.tb_gdi_ns), txt.tb_gdi1_ns / 1_000_000, txt.tb_gdi2_ns / 1_000_000, msv(txt.tb_rest_ns), per(txt.tb_gdi_ns + txt.tb_rest_ns, txt.tb_phases), @as(f64, @floatFromInt(txt.tb_gdi_max_ns)) / 1_000_000.0,
                });
            }
        }
        if (partial or self.frames % 120 == 0) {
            const st0 = b.stats;
            // 本帧新烘了几个相位（字形烘焙预算的账，见 text.zig 的 `bake_budget_us`）
            const text_baked_now = txt.phases_baked -% self.rec_phases_prev;
            self.rec_phases_prev = txt.phases_baked;
            std.debug.print(
                "[frame] #{d} {s} nodes={d} changed={d} dirty={d}rects ({d},{d} {d}x{d}) px={d} quads={d}/{d} verts={d} batches={d} copy={d}B atlas_up={d} build={d}us pack={d}us diff={d}us render={d}us text_baked={d} skipped={d} text_miss={d}\n",
                .{ self.frames, if (partial) "partial" else "full", sc.node_count, changed, st0.dirty_rects, st0.dirty_x, st0.dirty_y, st0.dirty_w, st0.dirty_h, st0.dirty_px, st0.quads, n, st0.vertices, st0.batches, st0.copy_bytes, txt.uploads, self.stat.prof_build_ns / 1000, self.stat.prof_quads_ns / 1000, self.stat.prof_diff_ns / 1000, self.stat.prof_render_ns / 1000, text_baked_now, txt.bake_skipped, txt.missingGlyphs() },
            );
            // 缺字归因：只要这一帧有字发不出来而**不是**预算原因，就把四个原因分开打出来。
            // 这类缺字以前是静默的——字没出来、也没计数，App 不知道该再要一帧（issue #13）
            if (txt.missingGlyphs() > 0) {
                std.debug.print("[textmiss] frame #{d} starve={d} font={d} gdi={d} alloc={d}\n", .{
                    self.frames, txt.miss_starve, txt.miss_font, txt.miss_gdi, txt.miss_alloc,
                });
            }
            std.debug.print("[prof] view={d}us solve={d}us scroll={d} max={d}\n", .{ self.stat.prof_view_ns / 1000, self.stat.prof_solve_ns / 1000, @as(i32, @intFromFloat(self.scroll)), @as(i32, @intFromFloat(self.sb_max_scroll)) });
        }
        // 每一帧都记一行（终端日志按 120 帧节流，记录器不节流）。
        // 关着的时候是一个 bool 判断，不进格式化。
        self.recFrame(!partial, sc.node_count, changed, b.stats, b.stats.quads, n);

        // HUD 刷新：拿这一帧的真实数字存起来，并请求一帧把它画出来。
        // 只在 hud_stale（有外部消息）时做，否则数字一帧一变就等于永远要重绘。
        // 例外：这一段还在烤字（新烘了字形）时也让面板跟一帧——烤字期间屏幕本来就在变，
        // 面板冻着只会让人误判「帧停了」（issue #13）。烤完 baked_now 归零，自激条件消失。
        {
            const baked_now = txt.phases_baked -% self.stat.hud_phases_prev;
            self.stat.hud_phases_prev = txt.phases_baked;
            if (!self.stat.hud_stale and baked_now > 0 and self.frames != self.stat.hud_frames) self.stat.hud_stale = true;
        }
        if (self.stat.hud_stale) {
            self.hud = b.stats;
            self.stat.hud_frames = self.frames;
            self.stat.hud_full = self.stat.full_frames;
            self.stat.hud_partial = self.stat.partial_frames;
            self.stat.hud_changed = changed;
            self.stat.hud_quads = n;
            self.stat.hud_stale = false;
            self.needs_frame = true;
        }
    }

    /// 分段计时汇总：攒满 120 帧打一行 avg/max，然后清零开下一个窗口。
    /// 清零是刻意的——不清的话 idle 帧会和滚动帧混在一起，平均值毫无意义。
    fn benchRecord(self: *App, b: *const backend_mod.Backend) void {
        const now = win32.nowNs();
        const seg = [8]u64{
            self.stat.prof_view_ns,
            self.stat.prof_solve_ns,
            self.stat.prof_quads_ns,
            self.stat.prof_diff_ns,
            b.bench_draw_ns,
            b.bench_blit_ns,
            b.bench_present_ns,
            if (self.stat.bench_last_ts == 0) 0 else now - self.stat.bench_last_ts,
        };
        self.stat.bench_last_ts = now;
        self.stat.bench_n += 1;
        for (seg, 0..) |v, i| {
            self.stat.bench_sum[i] += v;
            if (v > self.stat.bench_max[i]) self.stat.bench_max[i] = v;
        }
        if (self.stat.bench_n % 60 != 0 and now - self.stat.bench_win_ts < 2_000_000_000) return;
        self.stat.bench_win_ts = now;

        const n: u64 = self.stat.bench_n;
        std.debug.print(
            "[bench] n={d} | view {d}/{d} solve {d}/{d} quads {d}/{d} diff {d}/{d} | draw {d}/{d} blit {d}/{d} present {d}/{d} | dt {d}/{d} us\n",
            .{
                self.stat.bench_n,
                self.stat.bench_sum[0] / n / 1000,
                self.stat.bench_max[0] / 1000,
                self.stat.bench_sum[1] / n / 1000,
                self.stat.bench_max[1] / 1000,
                self.stat.bench_sum[2] / n / 1000,
                self.stat.bench_max[2] / 1000,
                self.stat.bench_sum[3] / n / 1000,
                self.stat.bench_max[3] / 1000,
                self.stat.bench_sum[4] / n / 1000,
                self.stat.bench_max[4] / 1000,
                self.stat.bench_sum[5] / n / 1000,
                self.stat.bench_max[5] / 1000,
                self.stat.bench_sum[6] / n / 1000,
                self.stat.bench_max[6] / 1000,
                self.stat.bench_sum[7] / n / 1000,
                self.stat.bench_max[7] / 1000,
            },
        );
        self.stat.bench_sum = @splat(0);
        self.stat.bench_max = @splat(0);
    }

    /// 命中测试：走**命中表**（不是整张快照），从后往前就是 z 序从高到低（看到的就是点得到的）
    fn hitTest(self: *App, x: f32, y: f32) ?u32 {
        var i: usize = self.hit_list.items.len;
        while (i > 0) {
            i -= 1;
            const h = self.hit_list.items[i];
            // 滚动容器里被裁掉的部分不可点
            if (h.clip) |c| {
                if (x < c[0] or x >= c[2] or y < c[1] or y >= c[3]) continue;
            }
            const r = h.rect;
            if (x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h) return h.id;
        }
        return null;
    }

    /// 每帧从快照重建命中表：按快照顺序追加（快照本身就是 z 序），跳过没有 hit_id 的装饰图元。
    /// 快照 400 条里可点的只有二十来条，这一步把"每次鼠标移动都要扫 400 条"降成扫 20 条（#27）
    ///
    /// **入表前先把矩形裁成"真的点得到的那一块"**：先按图元自己的 clip 裁，再裁到客户区。
    /// 不裁的话，滚到视口外的行会以整块矩形留在表里，`ZFLY_HITDUMP` 就会吐出一个
    /// 哪儿都点不到的矩形——接入方拿它算坐标、点到空处，还以为是自己算错了（外部接入方报的 issue #7）。
    fn rebuildHitList(self: *App) void {
        const cw: f32 = @floatFromInt(self.size[0]);
        const ch: f32 = @floatFromInt(self.size[1]);
        self.hit_list.clearRetainingCapacity();
        for (self.prev_snaps.items) |sn| {
            const id = sn.hit_id orelse continue;
            var x0 = sn.rect.x;
            var y0 = sn.rect.y;
            var x1 = sn.rect.x + sn.rect.w;
            var y1 = sn.rect.y + sn.rect.h;
            if (sn.clip) |c| {
                x0 = @max(x0, c[0]);
                y0 = @max(y0, c[1]);
                x1 = @min(x1, c[2]);
                y1 = @min(y1, c[3]);
            }
            x0 = @max(x0, 0);
            y0 = @max(y0, 0);
            x1 = @min(x1, cw);
            y1 = @min(y1, ch);
            if (x1 <= x0 or y1 <= y0) continue; // 整块都在视口外：本来就点不到，别进表
            self.hit_list.append(self.backing, .{
                .rect = .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 },
                .clip = sn.clip,
                .id = id,
            }) catch break;
        }
        // 变化检测按**几何指纹**走，不按条数：展开/收起、换行、滚动都会让矩形变但条数不变，
        // 老实现只比条数，于是 dump 一直吐上一版的 y（issue #7 现象二就是这么来的）
        var sig: u64 = 1469598103934665603;
        for (self.hit_list.items) |h| {
            for (std.mem.asBytes(&h.rect)) |b| sig = (sig ^ b) *% 1099511628211;
            sig = (sig ^ h.id) *% 1099511628211;
        }
        if (sig != self.hit_sig) {
            self.hit_sig = sig;
            std.debug.print("[hit] 命中表 {d} 项（场景图元 {d}，跳过 {d} 个非交互）\n", .{
                self.hit_list.items.len,
                self.prev_snaps.items.len,
                self.prev_snaps.items.len - self.hit_list.items.len,
            });
            // ZFLY_HITDUMP=1：几何变了才把整表打一遍（日志安静，且不会吐旧值）
            if (self.hit_dump == 1) self.dumpHitList(1);
        }
        // ZFLY_HITDUMP=2：每帧都打。同一份几何反复看、要逐帧对账时用这一档
        if (self.hit_dump >= 2) self.dumpHitList(2);
    }

    /// 把命中表逐条打出来，并**自证**：拿每个条目的中心点跑一次真实的 `hitTest`，
    /// 回读到的 id 不是自己就标 `MISS`。这一行回答的正是「dump 和真实命中是不是同源」——
    /// 以前只有坐标没有回读，消费方按它点错行，还以为是自己坐标算错了。
    fn dumpHitList(self: *App, level: u8) void {
        if (level >= 2) {
            std.debug.print("[hit] frame={d} 表 {d} 项（每帧转储）\n", .{ self.frames, self.hit_list.items.len });
        }
        var ok: usize = 0;
        var miss: usize = 0;
        for (self.hit_list.items, 0..) |h, i| {
            const cx = h.rect.x + h.rect.w * 0.5;
            const cy = h.rect.y + h.rect.h * 0.5;
            const got = self.hitTest(cx, cy);
            if (got != null and got.? == h.id) {
                ok += 1;
                std.debug.print("[hit]   id={d} x={d:.0} y={d:.0} w={d:.0} h={d:.0} z={d} verify=ok\n", .{
                    h.id, h.rect.x, h.rect.y, h.rect.w, h.rect.h, i,
                });
            } else {
                miss += 1;
                if (got) |o| {
                    std.debug.print("[hit]   id={d} x={d:.0} y={d:.0} w={d:.0} h={d:.0} z={d} verify=MISS 中心点命中 id={d}（被更上层盖住：轨道/容器类控件属于正常）\n", .{
                        h.id, h.rect.x, h.rect.y, h.rect.w, h.rect.h, i, o,
                    });
                } else {
                    std.debug.print("[hit]   id={d} x={d:.0} y={d:.0} w={d:.0} h={d:.0} z={d} verify=MISS 中心点什么都点不到（矩形被裁空了，是缺陷）\n", .{
                        h.id, h.rect.x, h.rect.y, h.rect.w, h.rect.h, i,
                    });
                }
            }
        }
        std.debug.print("[hit] 校验 ok={d} miss={d}（中心点回读 {d} 条）\n", .{ ok, miss, self.hit_list.items.len });
    }

    /// 旧的线性扫（只在 Debug 自测里当对照组用，正式路径不再走它）
    fn hitTestSnaps(self: *App, x: f32, y: f32) ?u32 {
        var i: usize = self.prev_snaps.items.len;
        while (i > 0) {
            i -= 1;
            const sn = self.prev_snaps.items[i];
            const id = sn.hit_id orelse continue;
            const r = sn.rect;
            if (sn.clip) |c| {
                if (x < c[0] or x >= c[2] or y < c[1] or y >= c[3]) continue;
            }
            if (x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h) return id;
        }
        return null;
    }

    /// 一次性自测（Debug）：在客户区撒一张网格点，旧线性扫与新命中表各跑一遍，报单次平均耗时。
    /// 顺便核对两条路径结果是否一致——省时间不能省正确性
    fn benchHit(self: *App) void {
        const w: f32 = @floatFromInt(self.size[0]);
        const h: f32 = @floatFromInt(self.size[1]);
        if (w <= 0 or h <= 0 or self.hit_list.items.len == 0) return;
        const step: f32 = @max(6, @sqrt(w * h / 4000));

        var n: u64 = 0;
        var agree: u64 = 0;

        const t_old = win32.nowNs();
        var y: f32 = 0;
        while (y < h) : (y += step) {
            var x: f32 = 0;
            while (x < w) : (x += step) {
                _ = self.hitTestSnaps(x, y);
                n += 1;
            }
        }
        const old_ns = win32.nowNs() - t_old;

        const t_new = win32.nowNs();
        y = 0;
        while (y < h) : (y += step) {
            var x: f32 = 0;
            while (x < w) : (x += step) {
                _ = self.hitTest(x, y);
            }
        }
        const new_ns = win32.nowNs() - t_new;

        // 第三趟只核对一致性，不计时（两条路径混在一趟里计时，数字会互相污染——第一版就踩了这个）
        y = 0;
        while (y < h) : (y += step) {
            var x: f32 = 0;
            while (x < w) : (x += step) {
                const a = self.hitTestSnaps(x, y);
                const b = self.hitTest(x, y);
                if (a == b) agree += 1 else std.debug.print("[warn] 命中不一致 ({d:.0},{d:.0})：旧 {?d} 新 {?d}\n", .{ x, y, a, b });
            }
        }

        if (n > 0) {
            std.debug.print("[bench] hitTest {d} 次：旧快照线性扫 {d} ns/次（{d} 条）→ 新命中表 {d} ns/次（{d} 条），{d:.2}×；结果一致 {d}/{d}\n", .{
                n,
                old_ns / n,
                self.prev_snaps.items.len,
                new_ns / n,
                self.hit_list.items.len,
                if (new_ns > 0) @as(f64, @floatFromInt(old_ns)) / @as(f64, @floatFromInt(new_ns)) else 0,
                agree,
                n,
            });
        }
    }

    /// 焦点在行之间移动。wrap=true 时循环（Tab），否则夹紧（上下键）
    /// M6：把点击的 x 换算成光标位置（按码点逐段量宽，取最近边界）。
    /// 量宽走 DirectWrite，所以这层不放进 text_edit.zig —— 那边要能在无窗测试里跑。
    /// 多行时先按 y 找视觉行（用上一帧记下的窗口起点与行高），再在该行里按 x 找列。
    /// 屏幕点 → 字节偏移（恒落在码点边界上）。多行按视觉行折行定位，单行按横坐标定位。
    fn offsetFromPoint(self: *App, x: f32, y: f32) ?usize {
        const t = if (self.text) |*tt| tt else return null;
        const size = self.cfg.metrics.size_row * self.scale;
        if (self.editor.multiline) {
            const s = self.scale;
            const pad = self.cfg.metrics.edit_pad * s;
            const avail_w = @max(8 * s, self.edit_avail - pad * 2);
            var mctx = MeasureCtx{ .t = t, .size = size, .weight = 400 };
            const lh = if (self.edit_lh > 0) self.edit_lh else @as(f32, @floatFromInt(t.lineHeightI(400, size)));
            const mx = text_edit.Editor.Metrics{ .ctx = &mctx, .measure = measureThunk, .line_height = lh };

            // 点到第几条视觉行（窗口内相对行号 + 窗口起点；夹到可见区内）
            const rel_y = @max(0, y - (self.edit_y + 4 * s));
            const row_in_win: usize = @intFromFloat(@floor(rel_y / @max(1, lh)));
            const want_index = self.edit_start_row + row_in_win;

            var it = self.editor.visualIter(avail_w, mx);
            var target = it.next() orelse return null;
            while (it.next()) |v| {
                if (v.index > want_index) break;
                target = v;
            }
            // 行内按 x 找码点边界（以行首为原点，横向不滚动）
            const rel_x = @max(0, x - self.edit_text_x);
            const etxt = self.editor.text();
            var i = target.start;
            var prev_w: f32 = 0;
            while (i < target.end) {
                const nxt = text_edit.nextIndex(etxt, i);
                const w = measureThunk(&mctx, etxt[target.start..nxt]);
                if (w > rel_x) {
                    if (rel_x >= (prev_w + w) * 0.5) i = nxt;
                    break;
                }
                i = nxt;
                prev_w = w;
            }
            return i;
        }
        const rel = @max(0, x - self.edit_text_x) + self.edit_skip_w;
        const s = self.editor.text();
        var i: usize = 0;
        var prev_w: f32 = 0;
        while (i < s.len) {
            const nxt = text_edit.nextIndex(s, i);
            const w = t.measure(s[0..nxt], size, 400);
            if (w > rel) {
                // 落在这一段里：过中点就算到下一个字
                if (rel >= (prev_w + w) * 0.5) i = nxt;
                break;
            }
            i = nxt;
            prev_w = w;
            if (nxt == s.len) i = s.len;
        }
        return i;
    }

    /// 点 / 拖输入框：把光标放到点上。`extend = true` 表示拖拽中——保留 anchor，拉出选区。
    fn setCursorFromX(self: *App, x: f32, y: f32, extend: bool) void {
        const at = self.offsetFromPoint(x, y) orelse return;
        if (extend) {
            self.editor.setCursorExtending(at);
        } else {
            self.editor.setCursor(at, false);
        }
        self.needs_frame = true;
    }

    /// 双击：选中这个词（中文连成一段、英文按词、标点自成一段）。
    fn selectWordAt(self: *App, x: f32, y: f32) void {
        const at = self.offsetFromPoint(x, y) orelse return;
        const r = text_edit.wordRangeAt(self.editor.text(), at);
        self.editor.setSelection(r.lo, r.hi);
        self.needs_frame = true;
    }

    /// 把光标位置报给输入法：组合串贴光标、候选窗贴下方。
    /// `COMPOSITIONFORM` 用客户区坐标，`CANDIDATEFORM` 按文档用屏幕坐标，
    /// 两套都算好一起传——文档和实践不一定一致，实测才是判据（见 README M6（四））。
    fn placeIme(self: *App, hwnd: win32.HWND) void {
        var cx: f32 = 0;
        var cy: f32 = 0;
        if (self.edit_target != null) {
            // 外部输入框的布局框架不知道，锚点只能由消费方经 `editCaret` 报进来
            cx = self.ext_caret[0];
            cy = self.ext_caret[1];
        } else {
            const t = if (self.text) |*tt| tt else return;
            const s = self.scale;
            const m = self.cfg.metrics;
            const size = m.size_row * s;
            if (self.editor.multiline) {
                // 多行：光标在视觉行里的 x + 该行在窗口中的 y（同一套窗口起点/行高）
                const pad = m.edit_pad * s;
                const avail_w = @max(8 * s, self.edit_avail - pad * 2);
                const lh = if (self.edit_lh > 0) self.edit_lh else @as(f32, @floatFromInt(t.lineHeightI(400, size)));
                var mctx = MeasureCtx{ .t = t, .size = size, .weight = 400 };
                const mx = text_edit.Editor.Metrics{ .ctx = &mctx, .measure = measureThunk, .line_height = lh };
                const c = self.editor.visualCaret(avail_w, mx);
                const row_in_win: usize = if (c.index >= self.edit_start_row) c.index - self.edit_start_row else 0;
                cx = self.edit_text_x + c.x;
                cy = self.edit_y + 4 * s + @as(f32, @floatFromInt(row_in_win)) * lh + lh * 0.5;
            } else {
                const pre = t.measure(self.editor.text()[0..self.editor.cursor], size, 400);
                cx = self.edit_text_x - self.edit_skip_w + pre;
                cy = self.edit_y + self.edit_h * 0.5;
            }
        }
        const client = win32.POINT{ .x = @intFromFloat(cx), .y = @intFromFloat(cy) };
        var screen = client;
        _ = win32.ClientToScreen(hwnd, &screen);
        _ = ime.place(hwnd, client.x, client.y, screen.x, screen.y);
    }

    /// 鼠标点进某个焦点控件：焦点跟过去，**不点亮焦点环**（环是键盘的提示）。
    /// 以前点输入框只进了编辑态、焦点 id 还停在别处，于是"点完再按 Tab"
    /// 会从旧位置继续走，读屏也不知道用户焦点挪到了哪儿。
    fn focusFromClick(self: *App, id: u32) void {
        for (self.tab_stops[0..self.tab_n]) |s| {
            if (s != id) continue;
            if (self.focus) |f| {
                if (f == id) return;
            }
            self.focus = id;
            self.focus_visible = false;
            self.needs_frame = true;
            self.syncEditMode();
            self.announceFocus();
            return;
        }
    }

    /// 焦点是否落在产品页表格里：整张表（`prod_list_id`）或表内某一行都算。
    fn prodListFocused(self: *App) bool {
        const f = self.focus orelse return false;
        if (f == prod_list_id) return true;
        return f >= prod_row_base and f < prod_row_base + @as(u32, @intCast(self.ui.prod_n));
    }

    /// 当前选中的视觉行号；没选中返回 null。
    fn prodSel(self: *App) ?usize {
        if (self.ui.prod_sel == 9999 or self.ui.prod_sel >= self.ui.prod_n) return null;
        return self.ui.prod_sel;
    }

    /// 选中第 `k` 个视觉行（null = 清掉选中）。**视觉行号和"数据下标"一起写**，
    /// 后者用来在排序/筛选之后把选中的文件追回来——只写行号的话，一排序选中的就换人了。
    fn prodSelect(self: *App, k: ?usize) void {
        if (k) |i| {
            if (i < self.ui.prod_n) {
                self.ui.prod_sel = i;
                self.ui.prod_sel_data = self.ui.prod_order[i];
                return;
            }
        }
        self.ui.prod_sel = 9999;
        self.ui.prod_sel_data = 9999;
    }

    /// 第三十批：表格行级键盘导航。
    /// 落点算法归 `widgets/listnav`（↑↓ 不环绕 / Home / End / PgUp / PgDn），
    /// 滚进可见区归 `VirtualList.reveal`——两个都是带测试的纯函数，这里只做接线。
    fn prodListNav(self: *App, m: widgets.listnav.Move) void {
        const n = self.ui.prod_n;
        if (n == 0) return;
        // 一屏行数与 `VirtualList` 用同一个来源，否则 PageDown 会差一行
        const page = prod_vis_rows;
        const cur: usize = self.prodSel() orelse switch (m) {
            // 还没选中：End 到末行，其余从首行进（第一次按 ↓ 就该选第一行）
            .end => n - 1,
            else => 0,
        };
        const next = widgets.listnav.next(cur, n, m, page);
        self.prodSelect(next);
        const vl = widgets.vlist.VirtualList{
            .id_base = prod_row_base,
            .count = n,
            .style = .{
                .row_h = 34,
                .view_h = 34 * @as(f32, @floatFromInt(prod_vis_rows)),
            },
        };
        self.ui.prod_vscroll = vl.reveal(self.scale, self.ui.prod_vscroll, next);
        // 焦点收到"整张表"上：行不是停靠点，焦点留在行 id 上按 Tab 会丢
        self.focus = prod_list_id;
        self.focus_visible = true;
        self.needs_frame = true;
        self.announceFocus();
    }

    /// 打开第 `k` 个视觉行（双击和回车共用）。只记录"打开了什么"，真打开交外部产品层。
    fn prodOpenRow(self: *App, k: usize) void {
        if (k >= self.ui.prod_n) return;
        const data = self.ui.prod_order[k];
        const ln = self.ui.prod_lens[data];
        @memcpy(self.ui.prod_open_label[0..ln], self.ui.prod_names[data][0..ln]);
        self.ui.prod_open_len = ln;
        self.ui.prod_open = data;
        self.prodSelect(k);
        std.debug.print("[prod] open {s}\n", .{self.ui.prod_open_label[0..ln]});
    }

    /// 键盘激活：空格 / 回车 = 对焦点控件"点一下"。
    ///
    /// 走的是鼠标抬起那条分派（`dispatchUp`），所以控件完全不需要知道事件从哪来——
    /// 这正是 MyGo 的口径：`click` 是语义事件，鼠标和键盘都只是它的来源。
    /// 唯一区别是**不许把焦点环关掉**（`focusVisible` 仍为真，键盘用户得看得见自己在哪）。
    ///
    /// 没做的：文本框里按空格应该打字（现在焦点在 TextField 上按空格也会被当成"激活"）。
    /// 那条要等编辑态接进焦点链——编辑中的按键已经在上面的 `edit_focus` 分支里被截走了，
    /// 没进编辑态时按空格激活也算合理（焦点环在框上）。
    fn activateFocused(self: *App) void {
        const id = self.focus orelse return;
        // 输入框的"默认动作"是进编辑态（回车不该当成点击，点它也不会切页）
        if (id == sid_edit) {
            self.setEditFocus(true);
            self.needs_frame = true;
            return;
        }
        self.dispatchUp(id);
        // dispatchUp 里可能把焦点给了别的行；激活后焦点环必须还在（键盘来的）
        self.focus_visible = true;
        self.needs_frame = true;
    }

    /// 焦点环：`focus_visible and focus != null` 时，在焦点控件外画一圈。
    /// 口径照 MyGo `paint.go:ring`：内边距 1、线宽 2、outline 语义。
    fn drawFocusRing(self: *App, sc: *scene.Scene, view_w: f32, s: f32) void {
        if (!self.focus_visible) return;
        const id = self.focus orelse return;
        const n = sc.findByHit(id) orelse return;
        const r = n.box.rect;
        if (r.w <= 0 or r.h <= 0) return;
        const ring = widgets.focusring.drawAt(
            sc,
            .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h },
            n.radius,
            .{},
            s,
        ) catch return;
        // 这一层是"已经建完树才加进来的"，自己求解一次
        sc.solveOverlayOne(ring, view_w);
    }

    fn moveFocus(self: *App, delta: i32, wrap: bool) void {
        const n: i32 = @intCast(row_count);
        var i: i32 = -1;
        if (self.focus) |f| {
            if (f >= sid_row_base) i = @intCast(@as(u32, f - sid_row_base));
        }
        i += delta;
        if (wrap) {
            if (i < 0) i = n - 1;
            if (i >= n) i = 0;
        } else {
            i = std.math.clamp(i, 0, n - 1);
        }
        self.focus = sidRow(@intCast(i));
        self.focus_visible = true;
        self.focus_reveal = true;
        self.needs_frame = true;
    }

    fn setFocus(self: *App, idx: usize) void {
        self.focus = sidRow(idx);
        self.focus_visible = true;
        self.focus_reveal = true;
        self.needs_frame = true;
    }

    /// 方向键：按**几何位置**找邻居（`widgets/spatial.zig`）。
    /// 不像 Tab 那样假定焦点在侧栏——左/右能跨栏，上/下在同一栏里走。
    /// 没有合适邻居就原地不动（不环绕，方向键跑到头就该停住）。
    fn moveFocusSpatial(self: *App, dir: widgets.spatial.Dir) void {
        const n = self.tab_n;
        if (n == 0) return;
        var cur: ?usize = null;
        if (self.focus) |f| {
            for (self.tab_stops[0..n], 0..) |s, i| {
                if (s == f) {
                    cur = i;
                    break;
                }
            }
        }
        if (cur == null) {
            // 焦点还没落在链上：往右/下进第一个，往左/上进最后一个
            const idx: usize = switch (dir) {
                .right, .down => 0,
                .left, .up => n - 1,
            };
            self.focusTo(self.tab_stops[idx]);
            return;
        }
        var rects: [128]widgets.spatial.Rect = undefined;
        for (0..n) |i| {
            const r = self.tab_rects[i];
            rects[i] = .{ .x = r[0], .y = r[1], .w = r[2], .h = r[3] };
        }
        if (widgets.spatial.pick(dir, rects[cur.?], rects[0..n], cur)) |hit| {
            self.focusTo(self.tab_stops[hit.idx]);
        }
    }

    fn focusTo(self: *App, id: u32) void {
        if (self.focus) |f| if (f == id) return;
        self.focus = id;
        self.focus_visible = true;
        self.focus_reveal = true;
        self.needs_frame = true;
        self.syncEditMode();
        self.announceFocus();
    }

    /// 第二十二批：焦点挪动后同步"编辑态"。以前只有鼠标点进输入框才 setEditFocus，
    /// 键盘 Tab 到输入框时焦点环在框上、但 edit_focus 还是 false —— 敲字一个都不进
    /// （WM_CHAR 全被丢），焦点挪走时光标继续闪。规则：焦点 == 主输入框 才进编辑态。
    fn syncEditMode(self: *App) void {
        const on = if (self.focus) |f| f == sid_edit else false;
        self.setEditFocus(on);
    }

    /// Tab / Shift+Tab：按本帧收集到的停靠点顺序走（MyGo 的 DOM 顺序）。    /// 与 `moveFocus` 不同，这里不假设焦点在侧栏——侧栏的行、面板里的控件
    /// 只要标了 `tabStop()` 就都在同一条链上。
    fn focusByTab(self: *App, dir: i32) void {
        const chain = widgets.focuschain.Chain{ .stops = self.tab_stops[0..self.tab_n] };
        const next = chain.step(self.focus, dir, true) orelse self.focus orelse return;
        if (self.focus) |f| {
            if (f == next) return;
        }
        self.focus = next;
        self.focus_visible = true;
        self.focus_reveal = true;
        self.needs_frame = true;
        self.syncEditMode();
        self.announceFocus();
    }

    /// 第二十一批：焦点变了就推一条 EVENT_OBJECT_FOCUS。读屏靠这个才知道要重念，
    /// 否则它只能靠轮询——那是几百毫秒级的延迟，键盘走着走着头就丢了。
    /// 只有 `acc_root` 建过（= 真有读屏连上来问过）才推，没人用无障碍时零开销。
    fn announceFocus(self: *App) void {
        if (self.acc_root == null) return;
        uia.notifyFocus(self.win.hwnd, accFocus(@ptrCast(self)));
    }
};

// 第十九批：多窗口。App 绑在窗口的 GWLP_USERDATA 上，wndProc 按窗口取；
// `g_app` 只在"绑上之前"兜底（CreateWindowExW 内部的 WM_NCCALCSIZE 等早期消息）。
var g_app: ?*App = null;
/// 同一线程里活着的 App（共享一个消息泵）。4 个是够用的上限：再多窗口就该另起进程了。
var g_apps: [4]?*App = .{ null, null, null, null };

/// 泵的防重入闸：`drawFrame` 里可能派发消息（Present 失败、外部钩子 PostMessage），
/// 那一路被 `WM_TIMER` 节拍器接住再进 `pumpAll` 就会把同一帧画两遍。
var pumping: bool = false;

/// 泵一轮：谁有变化画谁（多窗口共用一个泵）。返回这一轮是否真的出了帧。
///
/// 消息循环和「模态期节拍器」都走这里 —— 后者是原生文件对话框开着时帧不停的唯一通道：
/// `IFileDialog.Show` 跑自己的模态消息循环，外层 `while` 被卡住，只剩 `WM_TIMER`
/// 会被派发到本窗口。
fn pumpAll() bool {
    if (pumping) return false;
    pumping = true;
    defer pumping = false;
    var drew = false;
    for (&g_apps) |maybe| {
        const a = maybe orelse continue;
        if (!a.needs_frame) continue;
        a.drawFrame();
        // 第 1 步：首帧已 Present 到交换链，再让窗口露出来。
        // `frames` 由 drawFrame 自增，所以这里恰好只触发一次。
        if (a.frames == 1) {
            a.win.show();
            // 缩略图按钮必须等任务栏按钮真的存在（窗口已显示）之后才加：
            // 窗口还藏着时调 `ThumbBarAddButtons`，系统照样回 S_OK，但按钮不会出现。
            if (a.ui.thumb_buttons) a.installThumbButtons();
        }
        drew = true;
    }
    return drew;
}

fn registerApp(a: *App) void {
    for (&g_apps) |*slot| {
        if (slot.* == null) {
            slot.* = a;
            return;
        }
    }
    std.debug.print("[win] App 注册表满了（上限 4），这个窗口不会被消息泵驱动\n", .{});
}

fn unregisterApp(a: *App) void {
    for (&g_apps) |*slot| {
        if (slot.* == a) slot.* = null;
    }
}

fn liveApps() usize {
    var n: usize = 0;
    for (g_apps) |slot| {
        if (slot != null) n += 1;
    }
    return n;
}

/// 这个窗口属于哪个 App：先看窗口自己的 userdata，没有才回落到 g_app
fn appFor(hwnd: win32.HWND) ?*App {
    const raw = win32.GetWindowLongPtrW(hwnd, win32.GWLP_USERDATA);
    if (raw != 0) return @ptrFromInt(@as(usize, @intCast(raw)));
    return g_app;
}

/// 布尔型环境变量（只认 '1'）。给 main.zig 这类"启动前就要决定"的开关用。
pub fn envOn(name: []const u8) bool {
    var wname: [64]u16 = undefined;
    if (name.len >= wname.len - 1) return false;
    for (name, 0..) |c, i| wname[i] = c;
    wname[name.len] = 0;
    var buf: [8]u16 = undefined;
    const n = win32.GetEnvironmentVariableW(@ptrCast(&wname), &buf, buf.len);
    return n > 0 and buf[0] == '1';
}

// ---------------------------------------------------------------------------
// 第二十批：无障碍 Host 回调。全部按"第几个 Tab 停靠点"编号（-1 = 窗口自身），
// 不认 hit id——读屏只关心顺序和语义，id 是框架内部的事。
// ---------------------------------------------------------------------------

fn accApp(ctx: *anyopaque) *App {
    return @ptrCast(@alignCast(ctx));
}

fn accCount(ctx: *anyopaque) i32 {
    return @intCast(accApp(ctx).tab_n);
}

/// 第二十二批：输入框的"值"（读屏念的当前文字）。别的控件一律空。
fn accValue(ctx: *anyopaque, child: i32, out: [*]u8, cap: usize) usize {
    const a = accApp(ctx);
    if (child < 0) return 0;
    const i: usize = @intCast(child);
    if (i >= a.tab_n) return 0;
    const l: usize = a.tab_value_len[i];
    var n = @min(l, cap);
    while (n > 0 and n < l and (a.tab_values[i][n] & 0xC0) == 0x80) n -= 1;
    if (n == 0) return 0;
    @memcpy(out[0..n], a.tab_values[i][0..n]);
    return n;
}

fn accName(ctx: *anyopaque, child: i32, out: [*]u8, cap: usize) usize {
    const a = accApp(ctx);
    if (child < 0) {
        // 窗口自身：报窗口标题（现在标题固定是 zfly，页面名让用户自己读）
        const t = "zfly";
        const n = @min(t.len, cap);
        @memcpy(out[0..n], t[0..n]);
        return n;
    }
    const i: usize = @intCast(child);
    if (i >= a.tab_n) return 0;
    const l: usize = a.tab_name_len[i];
    var n = @min(l, cap);
    // 别切在半个 UTF-8 序列上
    while (n > 0 and n < l and (a.tab_names[i][n] & 0xC0) == 0x80) n -= 1;
    if (n == 0) return 0;
    @memcpy(out[0..n], a.tab_names[i][0..n]);
    return n;
}

fn accRole(ctx: *anyopaque, child: i32) u32 {
    if (child < 0) return uia.ROLE_SYSTEM_PANE;
    const a = accApp(ctx);
    const i: usize = @intCast(child);
    if (i >= a.tab_n) return uia.ROLE_SYSTEM_PANE;
    // 没标语义的停靠点按"列表项"报：读屏会念名字、允许回车激活，比 Pane 有用
    return if (a.tab_roles[i] == 0) uia.ROLE_SYSTEM_LISTITEM else a.tab_roles[i];
}

fn accState(ctx: *anyopaque, child: i32) u32 {
    const a = accApp(ctx);
    if (child < 0) return uia.STATE_SYSTEM_FOCUSABLE;
    const i: usize = @intCast(child);
    if (i >= a.tab_n) return uia.STATE_SYSTEM_INVISIBLE;
    var s: u32 = uia.STATE_SYSTEM_FOCUSABLE | a.tab_states[i];
    const r = a.tab_rects[i];
    if (r[2] <= 0 or r[3] <= 0) s |= uia.STATE_SYSTEM_OFFSCREEN;
    if (a.focus) |f| {
        if (f == a.tab_stops[i]) s |= uia.STATE_SYSTEM_FOCUSED;
    }
    return s;
}

fn accRect(ctx: *anyopaque, child: i32, out: *[4]i32) bool {
    const a = accApp(ctx);
    const o = a.clientOrigin();
    if (child < 0) {
        var cr: win32.RECT = undefined;
        if (win32.GetClientRect(a.win.hwnd, &cr) == 0) return false;
        out.* = .{ o.x, o.y, cr.right - cr.left, cr.bottom - cr.top };
        return true;
    }
    const i: usize = @intCast(child);
    if (i >= a.tab_n) return false;
    const r = a.tab_rects[i];
    if (r[2] <= 0 or r[3] <= 0) return false;
    out.* = .{
        o.x + @as(i32, @intFromFloat(@round(r[0]))),
        o.y + @as(i32, @intFromFloat(@round(r[1]))),
        @as(i32, @intFromFloat(@round(r[2]))),
        @as(i32, @intFromFloat(@round(r[3]))),
    };
    return true;
}

fn accFocus(ctx: *anyopaque) i32 {
    const a = accApp(ctx);
    const f = a.focus orelse return -1;
    for (a.tab_stops[0..a.tab_n], 0..) |id, i| {
        if (id == f) return @intCast(i);
    }
    return -1;
}

fn accFocusChild(ctx: *anyopaque, child: i32) void {
    const a = accApp(ctx);
    const i: usize = @intCast(child);
    if (i >= a.tab_n) return;
    a.focusTo(a.tab_stops[i]);
    a.needs_frame = true;
}

fn accActivate(ctx: *anyopaque, child: i32) void {
    const a = accApp(ctx);
    const i: usize = @intCast(child);
    if (i >= a.tab_n) return;
    a.focusTo(a.tab_stops[i]);
    a.activateFocused();
    a.needs_frame = true;
}

/// 自绘标题栏开关：WM_NCCALCSIZE 在 CreateWindowExW 内部就会到，那时 g_app 还是 null
var g_self_draw: bool = true;

// 排障开关 ZFLY_INPUT_DUMP：把输入/激活类消息按"到达顺序"整条记下来。
// 目的是区分三种机制——真按键、只合成 UP 的点击、激活/首次显示路径自己补发的点击。
// 缓存是因为 wndProc 每条消息都要过一遍，GetEnvironmentVariableW 在这里太贵。
var g_input_dump: ?bool = null;
var g_input_cnt: u32 = 0;
var g_input_last_t: i32 = 0;

fn inputDumpOn() bool {
    if (g_input_dump) |v| return v;
    const v = envOn("ZFLY_INPUT_DUMP");
    g_input_dump = v;
    return v;
}

/// 值得记的消息：激活/焦点/DPI 变化 + 客户区与非客户区的鼠标移动、按键、滚轮。
fn inputDumpWanted(msg: u32) bool {
    return switch (msg) {
        0x0006, 0x0007, 0x0008, 0x0021, 0x0086, 0x02E0 => true, // ACTIVATE / SETFOCUS / KILLFOCUS / MOUSEACTIVATE / NCACTIVATE / DPICHANGED
        0x0200, 0x0201, 0x0202, 0x0204, 0x0205, 0x020A, 0x020E => true, // 客户区：移动 / 左右键 / 滚轮
        0x00A0, 0x00A1, 0x00A2 => true, // 非客户区：移动 / 左键
        else => false,
    };
}

/// lParam 低 16 位当有符号取（客户区坐标，含负数的情形）。
fn lowSigned(v: isize) i32 {
    const u: usize = @bitCast(v);
    const lo: u16 = @truncate(u);
    return @as(i16, @bitCast(lo));
}

/// 鼠标族的消息处理。从 `wndProc` 里整块搬出来的（原来和 WM_CHAR 交错，所以是两段），
/// 一行没改：里面的 `return` 原本就是「return 出 WndProc」，进了函数语义不变。
fn mouseMsg(app: ?*App, hwnd: win32.HWND, msg: u32, w_param: win32.WPARAM, l_param: win32.LPARAM) win32.LRESULT {
    switch (msg) {
        win32.WM_MOUSEMOVE => {
            if (app) |a| {
                const x: f32 = @floatFromInt(@as(i16, @truncate(l_param & 0xffff)));
                const y: f32 = @floatFromInt(@as(i16, @truncate((l_param >> 16) & 0xffff)));
                // 认领过的拖拽，后续 move 只发给外部，框架完全不参与
                if (a.drag_claimed) {
                    _ = a.hookEvent(.{ .drag = .{ .phase = .move, .x = x, .y = y, .sid = a.drag_sid } });
                    return 0;
                }
                // 纯移动外发（节流到 1 像素；外部没认领就继续走框架 hover）
                if ((w_param & 0x0001) == 0 and
                    (x != a.last_ev_move[0] or y != a.last_ev_move[1]))
                {
                    a.last_ev_move = .{ x, y };
                    if (a.hookEvent(.{ .move = .{ .x = x, .y = y } })) return 0;
                }
                a.mouse = .{ x, y };
                // 在输入框里按住拖动：光标跟着走、anchor 留在按下点 → 拉出选区
                if (a.sel_drag and a.pressed == sid_edit and a.edit_target == null) {
                    a.setCursorFromX(x, y, true);
                }
                // 拖滑块：y 换成滚动量这件事交给控件自己的几何（和滑块画法同一套公式）
                if (a.drag and (w_param & 0x0001) != 0) {
                    a.scrollSidebar(y);
                    a.needs_frame = true;
                }
                // 产品页滚动条：拖着走（几何换算交给 Scrollbar.offsetAt）
                if (a.ui.prod_sb_drag and (w_param & 0x0001) != 0) {
                    const bar = a.prodScrollbar();
                    a.ui.prod_vscroll = bar.offsetAt(a.scale, y - a.ui.prod_sb_track_rect[1] - a.ui.prod_sb_grab);
                    a.needs_frame = true;
                    a.force_full = true;
                }
                // 产品页：同一套算法，只是列宽表换成 prod_w
                if (a.ui.prod_div_drag != null and (w_param & 0x0001) != 0) {
                    const col = a.ui.prod_div_drag.?;
                    if (col < a.ui.prod_w.len) {
                        a.ui.prod_w[col] = widgets.table.resizeWidth(a.scale, &a.ui.prod_w, col, x - a.ui.prod_rect[0] - a.ui.prod_div_off, 44);
                        a.needs_frame = true;
                        a.force_full = true;
                    }
                }
                // 第一次收到移动时登记「离开」通知，否则收不到 WM_MOUSELEAVE，
                // 鼠标移出窗口后 hover 会一直残留
                if (!a.tracking_leave) {
                    var tme = win32.TRACKMOUSEEVENT{
                        .cb_size = @sizeOf(win32.TRACKMOUSEEVENT),
                        .dw_flags = win32.TME_LEAVE,
                        .hwnd_track = hwnd,
                        .dw_hover_time = 0,
                    };
                    if (win32.TrackMouseEvent(&tme) != 0) a.tracking_leave = true;
                }
                const hovered = a.hitTest(x, y);
                if (hovered != a.hover) {
                    a.hover = hovered;
                    // 不标任何矩形：脏区由下一帧的 scene diff 自己算出来
                    a.needs_frame = true;
                }
            }
            return 0;
        },
        win32.WM_MOUSELEAVE => {
            if (app) |a| {
                // 系统只发一次，重新进入窗口时 WM_MOUSEMOVE 会再注册
                a.tracking_leave = false;
                a.mouse = .{ -1, -1 };
                if (a.hover != null) {
                    a.hover = null;
                    a.needs_frame = true;
                }
            }
            return 0;
        },
        win32.WM_LBUTTONDOWN => {
            if (app) |a| {
                const x: f32 = @floatFromInt(@as(i16, @truncate(l_param & 0xffff)));
                const y: f32 = @floatFromInt(@as(i16, @truncate((l_param >> 16) & 0xffff)));
                // 记下"这一次按下落在本窗口"：抬起时靠它判断 UP 是不是配对的。
                a.lbtn_down = true;
                // 右键菜单开着时左键只服务菜单：命中项就记成按下（抬起时再执行），
                // 点别处直接关掉。两种情况都不许改焦点、不许挪光标
                if (a.ctx_open) {
                    const id = a.hitTest(x, y);
                    if (id) |i| {
                        if (i >= sid_ctx_item_base and i < sid_ctx_item_base + @as(u32, @intCast(ctx_items.len))) {
                            a.pressed = i;
                            a.needs_frame = true;
                            return 0;
                        }
                        // 点在菜单的缝里或禁用的项上：什么都不做，菜单留着
                        if (i == sid_ctx_bg) return 0;
                    }
                    // 点在菜单外面：关菜单，并且把这次抬起也吞掉
                    a.ctx_open = false;
                    a.swallow_up = true;
                    a.hover = null;
                    a.needs_frame = true;
                    return 0;
                }
                // 先问外部。认领 start = 整条手势归它，
                // 框架不再判焦点、不再拖内建滚动条、抬起时也不补发 click
                const hit = a.hitTest(x, y);
                const hit_sid: u32 = if (hit) |i| i else 0;
                if (a.hookEvent(.{ .drag = .{ .phase = .start, .x = x, .y = y, .sid = hit_sid } })) {
                    a.drag_claimed = true;
                    a.drag_sid = hit_sid;
                    a.pressed = null;
                    a.needs_frame = true;
                    return 0;
                }
                // 产品页分隔线：同样按几何命中（表头高 34，边界在"累计列宽 × 缩放"处）
                if (a.ui.product_page and a.ui.prod_rect[2] > 0 and
                    y >= a.ui.prod_rect[1] and y <= a.ui.prod_rect[1] + 34 * a.scale)
                {
                    const xr = x - a.ui.prod_rect[0];
                    var acc: f32 = 0;
                    var hit_i: ?usize = null;
                    for (a.ui.prod_w, 0..) |wv, k| {
                        acc += wv * a.scale;
                        if (@abs(xr - acc) <= 4 * a.scale) {
                            hit_i = k;
                            break;
                        }
                    }
                    if (hit_i) |k| {
                        a.ui.prod_div_drag = k;
                        a.ui.prod_div_off = xr - acc;
                        a.needs_frame = true;
                        return 0;
                    }
                }
                // 产品页滚动条：按几何命中（轨道只有 12 宽，按 ID 命中要靠节点精确重叠，
                // 实测鼠标差 2px 就落空；这里和分隔线一样用 x 区间 ±4 兜住）
                if (a.ui.product_page and a.ui.prod_sb_track_rect[2] > 0 and a.ui.prod_sb_content > a.ui.prod_sb_view) {
                    const tr = a.ui.prod_sb_track_rect;
                    if (x >= tr[0] - 4 * a.scale and x <= tr[0] + tr[2] + 4 * a.scale and
                        y >= tr[1] and y <= tr[1] + tr[3])
                    {
                        const bar = a.prodScrollbar();
                        const ly = y - tr[1];
                        const within_thumb = ly >= bar.thumbAt(a.scale) and ly <= bar.thumbAt(a.scale) + bar.thumbLen(a.scale);
                        a.ui.prod_sb_grab = if (within_thumb) ly - bar.thumbAt(a.scale) else bar.thumbLen(a.scale) * 0.5;
                        a.ui.prod_vscroll = bar.offsetAt(a.scale, ly - a.ui.prod_sb_grab);
                        a.ui.prod_sb_drag = true;
                        a.pressed = null;
                        a.needs_frame = true;
                        return 0;
                    }
                }
                a.pressed = a.hitTest(x, y);
                // 产品页滚动条：按滑块记抓取偏移，按轨道直接跳
                if (a.pressed) |id| {
                    if (a.ui.product_page and (id == prod_sb_thumb_id or id == prod_sb_track_id)) {
                        if (a.ui.prod_sb_track_rect[3] > 0 and a.ui.prod_sb_content > a.ui.prod_sb_view) {
                            const bar = a.prodScrollbar();
                            const ly = y - a.ui.prod_sb_track_rect[1];
                            a.ui.prod_sb_grab = if (id == prod_sb_thumb_id)
                                ly - bar.thumbAt(a.scale)
                            else
                                bar.thumbLen(a.scale) * 0.5;
                            a.ui.prod_vscroll = bar.offsetAt(a.scale, ly - a.ui.prod_sb_grab);
                            a.ui.prod_sb_drag = true;
                            a.needs_frame = true;
                            return 0;
                        }
                    }
                }
                // 组合中点到哪儿都先把组合取消掉：不取消的话合成串会挂在一个
                // 已经失效的光标位置上（Win32 的标准行为也是点击即取消）
                if (a.ime_state.composing) {
                    _ = ime.cancel(hwnd);
                    a.ime_state.cancel();
                    a.ime_comp_len = 0;
                }
                // 点输入框：聚焦 + 按横坐标放光标；点别处：失焦
                if (a.pressed) |id| {
                    if (id == sid_edit) {
                        a.edit_target = null; // 点框架自己的输入框：路由收回框架
                        a.setEditFocus(true);
                        // 焦点也得跟过来：这条分支直接 return，走不到 dispatchUp 的
                        // `focusFromClick`，漏了的话"点完输入框再按 Tab"会从旧位置走
                        a.focusFromClick(sid_edit);
                        a.caret_on = true; // 刚点进来：亮的那半拍先显示，别一进来就是暗的
                        a.setCursorFromX(x, y, false);
                        a.sel_drag = true; // 按住拖动 = 拉选区
                        a.needs_frame = true;
                        return 0;
                    }
                    a.setEditFocus(false);
                } else {
                    a.setEditFocus(false);
                }
                // 滚动条：按滑块开始拖（记下抓取偏移），按轨道跳一页；两者都不动焦点
                if (a.pressed) |id| {
                    if (id == sid_scroll_thumb) {
                        a.drag = true;
                        a.drag_grab = y - a.sb_thumb[1];
                        a.needs_frame = true;
                        return 0;
                    }
                    if (id == sid_scroll_track) {
                        // 点轨道空白：控件自己翻一屏（步长 = view × 0.9）
                        a.scroll = a.sidebarBar().pageTo(a.scale, y - a.sb_track[1]);
                        a.needs_frame = true;
                        return 0;
                    }
                    // demo 虚拟列表的滚动条归 demo 自己认领（`.drag.start` 里按 sid 判断）
                }
                // 鼠标一动，焦点环就退场（环是键盘的提示，MyGo 的焦点可见性口径）。
                // 焦点本身交给 `dispatchUp` 里的 `focusFromClick`：它只认真正的
                // Tab 停靠点——以前这里是"点谁都把焦点摁上去"，点一下表头这种
                // 不可聚焦的装饰，焦点就挂在一个链外的 id 上，之后按 Tab 直接乱跳。
                if (a.pressed != null) a.focus_visible = false;
                a.needs_frame = true;
            }
            return 0;
        },
        // ---- IME：组合串自己画，候选窗交给输入法 ----
        ime.WM_IME_SETCONTEXT => {
            // 清掉"系统自己画组合串"这一位（不清就会和我们自绘的叠一层），
            // 其余 ISC_* 原样交回去；不在编辑态就不动，免得影响别的窗口行为
            if (app) |a| {
                if (a.edit_focus and w_param != 0) {
                    const lp = @as(usize, @bitCast(l_param));
                    const masked = lp & ~ime.ISC_SHOWUICOMPOSITIONWINDOW;
                    return win32.DefWindowProcW(hwnd, msg, w_param, @as(win32.LPARAM, @intCast(masked)));
                }
            }
            return win32.DefWindowProcW(hwnd, msg, w_param, l_param);
        },
        ime.WM_IME_STARTCOMPOSITION => {
            if (app) |a| {
                if (a.edit_focus) {
                    a.imeStart();
                    return 0;
                }
            }
            return win32.DefWindowProcW(hwnd, msg, w_param, l_param);
        },
        ime.WM_IME_COMPOSITION => {
            if (app) |a| {
                if (a.edit_focus) {
                    const flags: u32 = @truncate(w_param);
                    if ((flags & ime.GCS_RESULTSTR) != 0) {
                        var buf: [ime.max_comp]u8 = undefined;
                        const n = ime.compString(hwnd, ime.GCS_RESULTSTR, buf[0..]);
                        a.imeResult(buf[0..n]);
                    }
                    if ((flags & ime.GCS_COMPSTR) != 0) {
                        var buf: [ime.max_comp]u8 = undefined;
                        const n = ime.compString(hwnd, ime.GCS_COMPSTR, buf[0..]);
                        a.imeCompose(buf[0..n]);
                    }
                    a.placeIme(hwnd);
                    return 0;
                }
            }
            return win32.DefWindowProcW(hwnd, msg, w_param, l_param);
        },
        ime.WM_IME_ENDCOMPOSITION => {
            if (app) |a| {
                if (a.edit_focus) {
                    a.imeEnd();
                    return 0;
                }
            }
            return win32.DefWindowProcW(hwnd, msg, w_param, l_param);
        },
        ime.WM_IME_CHAR => {
            // 不能走 DefWindowProc：它会把这个消息转成 WM_CHAR，双写就是从那儿来的
            if (app) |a| {
                if (a.edit_focus) {
                    switch (a.ime_state.onImeChar()) {
                        .swallow => {},
                        .insert => {
                            const cp: u32 = @truncate(w_param & 0xFFFF);
                            if (cp >= 0x20 and cp != 0x7F) {
                                var buf: [4]u8 = undefined;
                                const n = utf8FromUtf16(cp, &buf);
                                if (n > 0) _ = a.activeEditor().insert(buf[0..n]);
                                a.needs_frame = true;
                            }
                        },
                    }
                    return 0;
                }
            }
            return 0;
        },
        win32.WM_LBUTTONDBLCLK => {
            if (app) |a| {
                const x: f32 = @floatFromInt(@as(i16, @truncate(l_param & 0xffff)));
                const y: f32 = @floatFromInt(@as(i16, @truncate((l_param >> 16) & 0xffff)));
                // 双击输入框：选中这个词（中文连成一段、英文按词）
                if (a.hitTest(x, y)) |id| {
                    if (id == sid_edit and a.edit_target == null) {
                        a.setEditFocus(true);
                        a.selectWordAt(x, y);
                        a.sel_drag = true; // 双击后还能接着拖
                        return 0;
                    }
                    // 产品页：双击表格行 = 打开（状态栏出文件名，行也选中）
                    if (a.ui.product_page and id >= prod_row_base and id < prod_row_base + @as(u32, @intCast(a.ui.prod_n))) {
                        const k: usize = id - prod_row_base;
                        if (k < a.ui.prod_n) {
                            // 打开逻辑与回车共用（`prodOpenRow`），别在两处各写一遍
                            a.prodOpenRow(k);
                            a.focus = id;
                            a.focus_visible = true;
                            a.needs_frame = true;
                            return 0;
                        }
                    }
                }
            }
            return 0;
        },
        win32.WM_LBUTTONUP => {
            if (app) |a| {
                // 孤立的 UP 不是点击：DOWN 落在别的窗口/桌面时，系统只把这一条 UP 给我们
                // （按下时的窗口才有隐式捕获）。抢前台、最小化恢复、从别处拖进来都会造出
                // 这种 UP——以前直接派发 click，就成了"凭空点了一下"。
                // 双击的第二下 UP 同样是孤立的：那一半的语义由 WM_LBUTTONDBLCLK 负责，
                // 不该再补一次 click。
                if (!a.lbtn_down) {
                    a.pressed = null;
                    a.swallow_up = false;
                    return 0;
                }
                a.lbtn_down = false;
                // 这一下按下只是用来关右键菜单的：抬起不许落到下面的控件上
                if (a.swallow_up) {
                    a.swallow_up = false;
                    a.pressed = null;
                    a.needs_frame = true;
                    return 0;
                }
                const x: f32 = @floatFromInt(@as(i16, @truncate(l_param & 0xffff)));
                const y: f32 = @floatFromInt(@as(i16, @truncate((l_param >> 16) & 0xffff)));
                // 认领过的拖拽，松手只通知外部（吞掉 click），框架状态一律复原
                if (a.drag_claimed) {
                    a.drag_claimed = false;
                    _ = a.hookEvent(.{ .drag = .{ .phase = .end, .x = x, .y = y, .sid = a.drag_sid } });
                    a.drag_sid = 0;
                    a.pressed = null;
                    a.needs_frame = true;
                    return 0;
                }
                const was_drag = a.drag;
                a.drag = false;
                // 产品页分隔线同理
                if (a.ui.prod_div_drag != null) {
                    a.ui.prod_div_drag = null;
                    a.pressed = null;
                    a.needs_frame = true;
                    return 0;
                }
                // 产品页滚动条松手
                if (a.ui.prod_sb_drag) {
                    a.ui.prod_sb_drag = false;
                    a.pressed = null;
                    a.needs_frame = true;
                    return 0;
                }
                a.pressed = null;
                // 选区的拖拽到此为止：松手之后再移动不动光标
                const was_sel_drag = a.sel_drag;
                a.sel_drag = false;
                if (was_sel_drag) {
                    // 拖过选区不算"点一下"：不分派 click，免得顺手翻转强调色
                    a.needs_frame = true;
                    return 0;
                }
                if (was_drag) {
                    // 拖完松手：不当点击分派，免得顺手把强调色翻转
                    a.needs_frame = true;
                    return 0;
                }
                a.needs_frame = true;
                a.dispatchUp(a.hitTest(x, y));
            }
            return 0;
        },
        // 捕获易手：按下的那一下已经不属于本窗口了，别让 `lbtn_down` 卡住
        // （否则下一次孤立 UP 会被误认成配对，等于把这个缺陷换了个入口）
        win32.WM_CAPTURECHANGED => {
            if (app) |a| a.lbtn_down = false;
            return 0;
        },
        win32.WM_RBUTTONDOWN => {
            if (app) |a| {
                const x: f32 = @floatFromInt(@as(i16, @truncate(l_param & 0xffff)));
                const y: f32 = @floatFromInt(@as(i16, @truncate((l_param >> 16) & 0xffff)));
                // 右键不抢焦点、不动光标：原来没焦点就补上焦点（Windows 也是这样），
                // 选区原样留着——"右键 → 复制"就是要复制当前选中的那段
                if (a.ime_state.composing) {
                    _ = ime.cancel(hwnd);
                    a.ime_state.cancel();
                    a.ime_comp_len = 0;
                }
                if (a.hitTest(x, y)) |id| {
                    if (id == sid_edit) {
                        a.edit_target = null; // 右键落在框架自己的输入框：路由收回框架
                        a.setEditFocus(true);
                        a.openCtx(x, y);
                        return 0;
                    }
                }
                if (a.ctx_open) {
                    a.ctx_open = false;
                    a.hover = null;
                    a.needs_frame = true;
                }
            }
            return 0;
        },
        // 右键的"抬起"什么都不做：菜单在按下的那一刻就开了
        win32.WM_RBUTTONUP => return 0,
        win32.WM_MOUSEWHEEL => {
            if (app) |a| {
                // w_param 高位是带符号 delta：先位截断成 u16 再 bitCast。
                // 别写 @intCast：-120 在这里是 0xFF88，@intCast 到 i16 会 panic integer does not fit
                const raw: u16 = @truncate((w_param >> 16) & 0xffff);
                const delta: i16 = @bitCast(raw);
                // 先问外部（先问，再动任何框架状态）。
                // l_param 是**屏幕坐标**，必须 ScreenToClient 才能和视图里的坐标对上；
                // 口径与 click 命中一致（客户区设备像素），不除 scale —— 要缩放由外部按 ViewApi.scale 自己除。
                // delta 翻成正的「格数」交给外部（Windows 向下滚是 -120，容易读反）。
                const cx: i16 = @truncate(l_param & 0xffff);
                const cy: i16 = @truncate((l_param >> 16) & 0xffff);
                var pt = win32.POINT{ .x = cx, .y = cy };
                _ = win32.ScreenToClient(hwnd, &pt);
                const ev = App.Event{ .wheel = .{
                    .x = @as(f32, @floatFromInt(pt.x)),
                    .y = @as(f32, @floatFromInt(pt.y)),
                    .delta = -@as(f32, @floatFromInt(delta)) / 120.0,
                } };
                // 认领 = 完全不碰框架自己的滚动状态（不 clamp、不整屏重绘）
                if (a.hookEvent(ev)) return 0;
                // 产品页：滚轮滚表格（一格 3 行，单位是像素 → 帧内 build 再帮忙夹）
                if (a.ui.product_page) {
                    const view_h = @as(f32, @floatFromInt(prod_vis_rows)) * 34 * a.scale;
                    const content_h = @as(f32, @floatFromInt(a.ui.prod_n)) * 34 * a.scale;
                    const max_off = @max(0, content_h - view_h);
                    const dy = ev.wheel.delta * 3 * 34 * a.scale;
                    a.ui.prod_vscroll = std.math.clamp(a.ui.prod_vscroll + dy, 0, max_off);
                    a.needs_frame = true;
                    a.force_full = true;
                    return 0;
                }
                // 一格滚轮 = wheel_rows 行；上限要等 buildView 才知道（那里才有视口高）
                const row_pitch = (a.cfg.metrics.row_h + a.cfg.metrics.row_gap) * a.scale;
                a.scroll -= @as(f32, @floatFromInt(delta)) / 120.0 * a.cfg.scroll.wheel_rows * row_pitch;
                a.scroll = @max(0, a.scroll);
                a.needs_frame = true;
                // 滚动帧默认整屏重绘。原来的理由是"三缓冲只回传脏区，补丁会打在错误的
                // 缓冲上（滚动重影）"，那条前提现在由后端每帧整屏 blit 兜住了；
                // 默认值先不动，`ZFLY_DEMO_PARTIAL_SCROLL=1` 可以走 partial 复现脏区盖不全。
                if (!a.ui.scroll_partial) a.force_full = true;
            }
            return 0;
        },
        // 只分派鼠标族进来，正常走不到这里；真走到了交给默认处理，不写 unreachable
        // （这层消息是排障时最需要看的地方，崩溃在这里反而挡住线索）。
        else => return win32.DefWindowProcW(hwnd, msg, w_param, l_param),
    }
}

/// 键盘族（WM_CHAR / WM_KEYDOWN）的消息处理。和 mouseMsg 一样是整块搬出来的：
/// 这两条在 switch 里被鼠标的分派行隔开，所以也是两段。里面的 `return` 原本就是
/// 「return 出 WndProc」，进函数后语义不变。
fn keyboardMsg(app: ?*App, hwnd: win32.HWND, msg: u32, w_param: win32.WPARAM, l_param: win32.LPARAM) win32.LRESULT {
    switch (msg) {
        win32.WM_CHAR => {
            if (app) |a| {
                if (a.edit_focus) {
                    // 自写输入法：字母/退格/数字/空格先归它，剩下的才进正文
                    if (a.own_ime) {
                        const cp0: u32 = @intCast(w_param & 0xFFFF);
                        if (a.ownImeChar(cp0)) return 0;
                    }
                    // 合成期一律不收：字符只从 IME 来。实测（伪造 STARTCOMPOSITION 后投 WM_CHAR）
                    // 这条不拦就会让字母直接插进已上屏文本，某些输入法合成期正好会发 WM_CHAR。
                    if (a.ime_state.composing) return 0;
                    const cp: u32 = @intCast(w_param & 0xFFFF);
                    // 控制字符（退格/回车/Tab 等）由 WM_KEYDOWN 处理，这里只管可见字符
                    if (cp >= 0x20 and cp != 0x7F) {
                        var buf: [4]u8 = undefined;
                        const n = utf8FromUtf16(cp, &buf);
                        if (n > 0) _ = a.activeEditor().insert(buf[0..n]);
                        a.recChar(cp);
                        a.caret_on = true;
                        a.needs_frame = true;
                    }
                }
                return 0;
            }
            return 0;
        },
        win32.WM_KEYDOWN => {
            if (app) |a| {
                // 先把按键给外部（外部视图要自己处理快捷键时用），
                // 只有外部认领才终止；不认领照旧走下面全套框架逻辑。
                if (a.hookEvent(.{ .key = @truncate(w_param) })) {
                    a.caret_on = true;
                    return 0;
                }
                // 右键菜单开着时 Esc 只关菜单，不往下走到"退出编辑 / 关窗"
                if (a.ctx_open and w_param == VK_ESCAPE) {
                    a.ctx_open = false;
                    a.hover = null;
                    a.needs_frame = true;
                    return 0;
                }
                // 输入框有焦点时先吃掉编辑键。Shift = 扩选，Ctrl+A = 全选；
                // 其余键一律吞掉，免得顺手把全局快捷键（Tab/空格/方向键）触发一遍
                // F5：重读 zfly.ini 并整屏重绘。调间距、配色、字号、卡片宽不用重新编译。
                if (w_param == VK_F5) {
                    a.reloadCfg();
                    return 0;
                }
                if (a.edit_focus) {
                    // 任何编辑键都把光标拉回"亮"的半拍（不然打完字光标正好暗着，像丢了）
                    a.caret_on = true;
                    if (a.ime_state.composing) {
                        // 演练正在跑：Esc 中断（只取消组合，不顺手退出编辑 / 关窗）
                        if (w_param == VK_ESCAPE and a.ui.ime_probe_step != 0) {
                            a.stopImeDemo(false);
                            return 0;
                        }
                        // 合成中：Esc / Enter / 空格 / Backspace / Delete / 方向键全是输入法的，
                        // 应用层一个都不许碰——顺序反了就是"Esc 关窗""退格删掉已上屏的字"
                        return win32.DefWindowProcW(hwnd, msg, w_param, l_param);
                    }
                    // F9：不依赖输入法，走一遍完整合成时序（逐字 → 上屏）。
                    // 验收用：没有 HIMC 也能把组合串相关的代码路径全跑一遍
                    if (w_param == VK_F9) {
                        a.startImeDemo();
                        return 0;
                    }
                    const shift = keyDown(VK_SHIFT);
                    const ctrl = keyDown(VK_CONTROL);
                    // 这一整块都要打在当前编辑目标上（外部绑定的那个或框架内建的）
                    const ed = a.activeEditor();
                    switch (w_param) {
                        VK_LEFT => {
                            ed.left(shift);
                            a.needs_frame = true;
                            return 0;
                        },
                        VK_RIGHT => {
                            ed.right(shift);
                            a.needs_frame = true;
                            return 0;
                        },
                        VK_HOME => {
                            ed.home(shift);
                            a.needs_frame = true;
                            return 0;
                        },
                        VK_END => {
                            ed.end(shift);
                            a.needs_frame = true;
                            return 0;
                        },
                        VK_BACK => {
                            ed.backspace();
                            a.needs_frame = true;
                            return 0;
                        },
                        VK_DELETE => {
                            ed.delete();
                            a.needs_frame = true;
                            return 0;
                        },
                        VK_A => {
                            if (ctrl) {
                                ed.selectAll();
                                a.needs_frame = true;
                            }
                            return 0;
                        },
                        // 剪贴板：无选区时 Ctrl+C/X 不动作（单行输入框的老规矩）
                        VK_C => {
                            if (ctrl) a.clipCopy(false);
                            return 0;
                        },
                        VK_X => {
                            if (ctrl) a.clipCopy(true);
                            return 0;
                        },
                        VK_V => {
                            if (ctrl) a.clipPaste();
                            return 0;
                        },
                        // 撤销/重做：Ctrl+Z 撤、Ctrl+Shift+Z 或 Ctrl+Y 重做（Windows 的通行两套）
                        VK_Z => {
                            if (ctrl) {
                                if (shift) {
                                    const ok = ed.redo();
                                    if (ok) a.needs_frame = true;
                                    std.debug.print("[edit] redo {s} len={d}\n", .{ if (ok) "ok" else "none", ed.text().len });
                                } else {
                                    const ok = ed.undo();
                                    if (ok) a.needs_frame = true;
                                    std.debug.print("[edit] undo {s} len={d}\n", .{ if (ok) "ok" else "none", ed.text().len });
                                }
                            }
                            return 0;
                        },
                        VK_Y => {
                            if (ctrl) {
                                const ok = ed.redo();
                                if (ok) a.needs_frame = true;
                                std.debug.print("[edit] redo {s} len={d}\n", .{ if (ok) "ok" else "none", ed.text().len });
                            }
                            return 0;
                        },
                        // 老式编辑快捷键：Ctrl+Insert 复制、Shift+Insert 粘贴（与控制台习惯一致）
                        VK_INSERT => {
                            if (ctrl) {
                                a.clipCopy(false);
                            } else if (shift) {
                                a.clipPaste();
                            }
                            return 0;
                        },
                        // 多行：上下键按**视觉行**移动（软换行后逐行走，列用像素保持）；
                        // 单行模式下 up/down 自身是 no-op。edit_mx_w 是上一帧 buildEditMultiline
                        // 刷进来的可用宽，为 0 时（还没画过）退回逻辑行的按码点列版本。
                        VK_UP, VK_DOWN => {
                            // 视觉行移动要量字上下文，那是框架内建输入框才有的几何；
                            // 外部输入框退回按码点列的 up/down（它自己知道自己的布局）
                            if (a.edit_target == null and ed.multiline and a.edit_mx_w > 0) {
                                const mx = text_edit.Editor.Metrics{
                                    .ctx = &a.edit_mctx,
                                    .measure = measureThunk,
                                    .line_height = a.edit_lh,
                                };
                                if (w_param == VK_UP) {
                                    ed.upVisual(shift, a.edit_mx_w, mx);
                                } else {
                                    ed.downVisual(shift, a.edit_mx_w, mx);
                                }
                            } else if (w_param == VK_UP) {
                                ed.up(shift);
                            } else {
                                ed.down(shift);
                            }
                            a.needs_frame = true;
                            return 0;
                        },
                        // Tab 让出去移焦点；回车在多行里是换行，单行才"确认后退出编辑"
                        VK_TAB => {
                            a.setEditFocus(false);
                            a.focusByTab(if (keyDown(VK_SHIFT)) -1 else 1);
                            return 0;
                        },
                        VK_RETURN => {
                            // insertNewline 在单行模式返回 0（没插），据此判定"该提交了"
                            const wrote = ed.insertNewline();
                            std.debug.print("[edit] enter wrote={d} len={d} ml={}\n", .{ wrote, ed.text().len, ed.multiline });
                            if (wrote != 0) {
                                a.needs_frame = true;
                                return 0;
                            }
                            // 单行回车 = 提交：**先**通知产品（此刻还没失焦，它还要读原文），再失焦。
                            // 产品不挂这个回调就是老行为：只失焦、只打日志。
                            if (a.view_hook.on_edit_submit) |f| {
                                if (a.edit_target) |tid| {
                                    var submit_api = App.ViewApi{ .host = a, .scene = null, .scale = a.scale, .client_w = @floatFromInt(a.size[0]), .client_h = @floatFromInt(a.size[1]) };
                                    const took = f(a.view_hook.ctx, &submit_api, tid);
                                    std.debug.print("[edit] 回车提交 id={d}（产品认领={}）\n", .{ tid, took });
                                }
                            }
                            a.setEditFocus(false);
                            return 0;
                        },
                        VK_ESCAPE => {
                            a.setEditFocus(false);
                            std.debug.print("[edit] \"{s}\"\n", .{ed.text()});
                            return 0;
                        },
                        else => return 0,
                    }
                }
                // 第三十批：产品页表格的行级键盘。焦点在这张表里时，方向键归列表，
                // 不再走"焦点在控件之间跳"的空间导航（那是整张表作为一个控件的语义）。
                if (a.ui.product_page and a.prodListFocused()) {
                    if (widgets.listnav.fromKey(@intCast(w_param))) |m| {
                        a.prodListNav(m);
                        return 0;
                    }
                    if (w_param == VK_RETURN or w_param == VK_SPACE) {
                        if (a.prodSel()) |k| {
                            a.prodOpenRow(k);
                            a.focus = prod_list_id;
                            a.focus_visible = true;
                            a.needs_frame = true;
                        }
                        return 0;
                    }
                }
                switch (w_param) {
                    VK_ESCAPE => a.win.close(), // 第十九批：只关当前窗口，不再直接退整个进程
                    VK_TAB => a.focusByTab(if (keyDown(VK_SHIFT)) -1 else 1),
                    VK_UP => a.moveFocusSpatial(.up),
                    VK_DOWN => a.moveFocusSpatial(.down),
                    VK_LEFT => a.moveFocusSpatial(.left),
                    VK_RIGHT => a.moveFocusSpatial(.right),
                    VK_HOME => {
                        if (a.tab_n > 0) a.focusTo(a.tab_stops[0]);
                    },
                    VK_END => {
                        if (a.tab_n > 0) a.focusTo(a.tab_stops[a.tab_n - 1]);
                    },
                    VK_PRIOR => a.moveFocus(-6, false),
                    VK_NEXT => a.moveFocus(6, false),
                    VK_RETURN, VK_SPACE => a.activateFocused(),
                    else => {},
                }
                return 0;
            }
            return 0;
        },
        // 只分派键盘族进来；真走到了按默认处理，理由同 mouseMsg。
        else => return win32.DefWindowProcW(hwnd, msg, w_param, l_param),
    }
}

fn geometryMsg(app: ?*App, hwnd: win32.HWND, msg: u32, w_param: win32.WPARAM, l_param: win32.LPARAM) win32.LRESULT {
    switch (msg) {
        win32.WM_NCCALCSIZE => {
            if (!g_self_draw) return win32.DefWindowProcW(hwnd, msg, w_param, l_param);
            if (w_param == 0) return 0;
            const p: *win32.NCCALCSIZE_PARAMS = @ptrFromInt(@as(usize, @intCast(l_param)));
            // 最大化时窗口矩形被系统往四边各撑开「可拉伸边框 + 隐形边框」，
            // 不退回去的话客户区会跑到屏幕外面，窗口内容被裁掉一圈
            if (win32.IsZoomed(hwnd) != 0) {
                const f = win32.frameInset(hwnd);
                p.rgrc[0].left += f;
                p.rgrc[0].right -= f;
                p.rgrc[0].top += f;
                p.rgrc[0].bottom -= f;
            }
            return 0;
        },
        win32.WM_NCHITTEST => {
            const a = app orelse return win32.DefWindowProcW(hwnd, msg, w_param, l_param);
            if (!g_self_draw) return win32.DefWindowProcW(hwnd, msg, w_param, l_param);
            return a.hitNonClient(hwnd, l_param);
        },
        win32.WM_GETMINMAXINFO => {
            const mmi: *win32.MINMAXINFO = @ptrFromInt(@as(usize, @intCast(l_param)));
            // 最小拖拽尺寸走配置（metrics.min_w / min_h），不再写死 760×480：
            // demo 面板需要那个宽度，天气卡片这种窄形态不需要。
            if (app) |a| {
                const m = a.cfg.metrics;
                mmi.pt_min_track = .{
                    .x = @intFromFloat(m.min_w * a.scale),
                    .y = @intFromFloat(m.min_h * a.scale),
                };
            }
            return 0;
        },
        win32.WM_SIZE => {
            // flip 模型下最小化时客户区为 0，ResizeBuffers 会返回 INVALID_CALL；
            // 直接跳过，恢复时系统会再发一次带真实尺寸的 WM_SIZE
            if (w_param == win32.SIZE_MINIMIZED) return 0;
            const w: u32 = @intCast(l_param & 0xffff);
            const h: u32 = @intCast((l_param >> 16) & 0xffff);
            if (app) |a| {
                a.size = .{ @max(1, w), @max(1, h) };
                a.maximized = (w_param == win32.SIZE_MAXIMIZED);
                if (a.backend) |*b| b.resize(a.size[0], a.size[1]);
                a.needs_frame = true;
                a.force_full = true;
            }
            return 0;
        },
        win32.WM_EXITSIZEMOVE => {
            // 拖动结束：布局已定，补两帧整屏重拷（只搬像素、不重画）。
            // 拖动中每次 WM_SIZE 都会真 resize（不然内容被 DWM 拉伸发糊），
            // 重画躲不掉一次；但"再补几帧"没必要每帧都重画。
            if (app) |a| {
                if (a.backend) |*b| b.requestResync(2);
                a.needs_frame = true;
                a.savePlacement();
            }
            return 0;
        },

        else => return win32.DefWindowProcW(hwnd, msg, w_param, l_param),
    }
}

fn wndProc(hwnd: win32.HWND, msg: u32, w_param: win32.WPARAM, l_param: win32.LPARAM) callconv(.winapi) win32.LRESULT {
    const app = appFor(hwnd);

    // 排障开关：ZFLY_MSGDUMP=1 把收到的消息号打出来（高频的移动/计时/绘制不打）
    if (msg != win32.WM_MOUSEMOVE and msg != win32.WM_TIMER and
        msg != win32.WM_PAINT and msg != win32.WM_NCHITTEST and envOn("ZFLY_MSGDUMP"))
    {
        std.debug.print("[msg] 0x{X:0>4} w={d} l={d}\n", .{ msg, w_param, l_param });
    }

    // 排障开关 ZFLY_INPUT_DUMP=1：输入/激活类消息逐条落盘。
    // t 是系统投递时刻，dt 是距上一条被记录消息的毫秒差；合成/补发的消息要么 t=0，
    // 要么 dt 与前后条断裂，一眼能看出来。cur 是此刻光标屏幕坐标，用来判"是不是
    // 光标本来就压在那张卡片上"。上限 600 条，防止真有移动风暴时刷爆日志。
    if (inputDumpOn() and inputDumpWanted(msg) and g_input_cnt < 600) {
        const t = win32.GetMessageTime();
        const dt = t -% g_input_last_t;
        g_input_last_t = t;
        g_input_cnt += 1;
        var cur = win32.POINT{ .x = 0, .y = 0 };
        _ = win32.GetCursorPos(&cur);
        // 左键"此刻是否物理按下"：GetKeyState 高位为 1（i16 负数）才算按下，
        // 低位是 toggle，直接打原始值会让人误读成"一直按着"。
        const lbtn_down: u8 = @intFromBool(win32.GetKeyState(0x01) < 0);
        std.debug.print(
            "[in] #{d} t={d} dt={d} msg=0x{X:0>4} x={d} y={d} wp=0x{X} cur=({d},{d}) lbtn={d}\n",
            .{ g_input_cnt, t, dt, msg, lowSigned(l_param), lowSigned(l_param >> 16), w_param, cur.x, cur.y, lbtn_down },
        );
    }

    switch (msg) {
        // 第二十批：读屏来问"这个窗口有什么东西"。只接 OBJID_CLIENT（客户区），
        // 其余 objid（标题栏/滚动条那些系统画的）继续交给 DefWindowProc。
        uia.WM_GETOBJECT => {
            if (app) |a| {
                if (l_param == uia.OBJID_CLIENT_U and !envOn("ZFLY_A11Y_OFF")) {
                    const r = uia.expose(a.accessible(), w_param);
                    return r;
                }
            }
            return win32.DefWindowProcW(hwnd, msg, w_param, l_param);
        },
        // 第十六批：拖放收文件。HDROP 只在这次消息里有效，处理完必须 DragFinish
        drop.WM_DROPFILES => {
            const h: std.os.windows.HANDLE = @ptrFromInt(@as(usize, @intCast(w_param)));
            if (app) |a| {
                if (a.hookEvent(.{ .drop = .{ .hdrop = h } })) {
                    drop.finish(h);
                    return 0;
                }
                a.onDrop(h);
            }
            drop.finish(h);
            return 0;
        },
        // 自绘标题栏：把非客户区整个让给客户区（返回 0 = 客户区矩形就用你算的那个）
        win32.WM_NCCALCSIZE, win32.WM_NCHITTEST, win32.WM_GETMINMAXINFO => return geometryMsg(app, hwnd, msg, w_param, l_param),
        win32.WM_PAINT => {
            _ = win32.ValidateRect(hwnd, null);
            if (app) |a| {
                a.needs_frame = true;
                a.force_full = true;
            }
            return 0;
        },
        win32.WM_ERASEBKGND => return 1,
        win32.WM_SIZE, win32.WM_EXITSIZEMOVE => return geometryMsg(app, hwnd, msg, w_param, l_param),
        win32.WM_SETFOCUS => {
            // 编辑态下把闪烁计时器挂回来（拿回焦点时才开始闪）
            if (app) |a| {
                if (a.edit_focus and a.caret_timer_id == 0) {
                    a.caret_timer_id = win32.SetTimer(hwnd, 0, caret_blink_ms, null);
                    a.caret_on = true;
                    a.needs_frame = true;
                }
            }
            return 0;
        },
        win32.WM_KILLFOCUS => {
            // 切到别的窗口：弹着的浮层收起来（系统菜单同样是失焦即关）。
            // 输入焦点本身留在原处——回来接着编辑，不用再点一次
            if (app) |a| {
                // 失焦时把"按下"状态归零：按着鼠标切走（Alt+Tab / Win+D），
                // 那一对 DOWN/UP 已经不完整了，回来后的 UP 不能算点击
                a.lbtn_down = false;
                if (a.ctx_open or a.menu_open) {
                    a.ctx_open = false;
                    a.menu_open = false;
                    a.hover = null;
                    a.needs_frame = true;
                }
                // 后台窗口不该每 530ms 画一帧：计时器跟着窗口焦点走
                if (a.caret_timer_id != 0) {
                    _ = win32.KillTimer(hwnd, a.caret_timer_id);
                    a.caret_timer_id = 0;
                    a.caret_on = true;
                    a.needs_frame = true;
                }
            }
            return 0;
        },
        WM_APP_WAKE => {
            // 后台线程唤醒。没人认领就至少补一帧（消费方自己 poll 队列）。
            if (app) |a| {
                if (!a.hookEvent(.{ .wake = {} })) a.needs_frame = true;
            }
            return 0;
        },
        win32.WM_TIMER => {
            // 几个计时器共用一条消息：w_param 是 id。
            // 0 = 光标闪烁（翻一下可见性），2 = F9 演练（推进一步合成），3 = cfg 轮询，
            // 4 = 补间，5 = 模态期节拍器（对话框开着时推帧），≥100 = 外部注册的
            if (app) |a| {
                const tid: usize = @truncate(w_param);
                if (tid == ime_probe_timer_id) {
                    a.advanceImeDemo();
                } else if (tid == cfg_watch_timer_id) {
                    a.pollCfg();
                } else if (tid == modal_tick_id) {
                    // 原生对话框开着：嵌套模态循环把外层泵卡住了，借这条 WM_TIMER 推帧
                    if (a.modal_probe) a.needs_frame = true;
                    if (pumpAll()) a.modal_frames +%= 1;
                } else if (tid >= hook_timer_base) {
                    // 外部注册的定时器，原样把句柄交回去
                    _ = a.hookEvent(.{ .timer = tid });
                } else {
                    a.caret_on = !a.caret_on;
                    a.needs_frame = true;
                }
            }
            return 0;
        },
        win32.WM_DPICHANGED => {
            if (app) |a| {
                a.scale = a.win.dpiScale();
                a.frame_px = win32.frameInsetForDpi(a.win.dpi());
                a.needs_frame = true;
                a.force_full = true;
            }
            return 0;
        },
        win32.WM_SETTINGCHANGE => {
            // lParam = 设置名（宽字符）；空 = 一批都变了。
            // 注意：这条是"只能同步发"的消息（ERROR_MESSAGE_SYNC_ONLY=1159），
            // 测试里 PostMessage 会直接失败，要用 SendMessage 或
            // SendMessageTimeout(HWND_BROADCAST, ...) 才发得进去。
            if (app) |a| a.onSettingChange(l_param);
            return 0;
        },
        win32.WM_THEMECHANGED => {
            if (app) |a| a.onSystemTheme();
            return 0;
        },
        win32.WM_SYSCOLORCHANGE => {
            if (app) |a| a.hookSystem(.{ .colors_changed = {} });
            return 0;
        },
        win32.WM_FONTCHANGE => {
            if (app) |a| a.onSystemFonts();
            return 0;
        },
        hotkey_mod.WM_HOTKEY => {
            // wParam = 热键 id，lParam = 修饰键|虚拟键码（这里只关心 id）
            if (app) |a| _ = a.hookEvent(.{ .hotkey = @intCast(w_param) });
            return 0;
        },
        win32.WM_COMMAND => {
            // 任务栏缩略图按钮：HIWORD(wParam) = THBN_CLICKED，LOWORD(wParam) = iId。
            // 其它 WM_COMMAND（菜单、子控件）不归框架管，交给 DefWindowProc。
            if (w_param >> 16 == taskbar_mod.THBN_CLICKED) {
                const id: u32 = @as(u16, @truncate(w_param & 0xFFFF));
                if (app) |a| {
                    if (!a.hookEvent(.{ .thumb_click = id })) {
                        if (a.ui.thumb_buttons) {
                            std.debug.print("[demo] 缩略图按钮 {d} 被点\n", .{id});
                        } else {
                            std.debug.print("[taskbar] 缩略图按钮 {d} 被点，没人认领\n", .{id});
                        }
                    }
                }
                return 0;
            }
            return win32.DefWindowProcW(hwnd, msg, w_param, l_param);
        },
        win32.WM_MOUSEMOVE, win32.WM_MOUSELEAVE, win32.WM_LBUTTONDOWN => return mouseMsg(app, hwnd, msg, w_param, l_param),
        win32.WM_CHAR => return keyboardMsg(app, hwnd, msg, w_param, l_param),
        win32.WM_LBUTTONDBLCLK, win32.WM_LBUTTONUP, win32.WM_CAPTURECHANGED, win32.WM_RBUTTONDOWN, win32.WM_RBUTTONUP, win32.WM_MOUSEWHEEL => return mouseMsg(app, hwnd, msg, w_param, l_param),
        win32.WM_KEYDOWN => return keyboardMsg(app, hwnd, msg, w_param, l_param),
        win32.WM_DESTROY => {
            if (app) |a| {
                a.savePlacement();
                // 第十九批：窗口死了就从泵里摘掉；**最后一个**窗口才结束消息循环。
                // 以前这里无条件 PostQuitMessage，多窗口时关掉一个会把整进程带走。
                unregisterApp(a);
            }
            if (liveApps() == 0) win32.PostQuitMessage(0);
            return 0;
        },
        else => {
            // 托盘：回调消息号是 `WM_APP + 100 + id`，按区间认
            if (msg >= tray_msg_lo and msg < tray_msg_hi) {
                if (app) |a| a.onTrayMessage(w_param, l_param);
                return 0;
            }
            // `TaskbarCreated`：Explorer 重启后广播这条消息，id 每次开机都可能不同，
            // 所以只能在这里动态比，不能写成 switch 的一个 case
            const tc = tray.taskbarCreated();
            if (tc != 0 and msg == tc) {
                if (app) |a| a.readdTray();
                return 0;
            }
            return win32.DefWindowProcW(hwnd, msg, w_param, l_param);
        },
    }
}

/// UTF-16 码元 → UTF-8 字节（只处理 BMP；代理对等 IME 那轮再补）
fn utf8FromUtf16(cp: u32, out: *[4]u8) usize {
    if (cp < 0x80) {
        out[0] = @intCast(cp);
        return 1;
    }
    if (cp < 0x800) {
        out[0] = @intCast(0xC0 | (cp >> 6));
        out[1] = @intCast(0x80 | (cp & 0x3F));
        return 2;
    }
    if (cp < 0x10000) {
        out[0] = @intCast(0xE0 | (cp >> 12));
        out[1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        out[2] = @intCast(0x80 | (cp & 0x3F));
        return 3;
    }
    return 0;
}

/// 修饰键是否按下：GetKeyState 高位（0x8000 置位）表示"此刻按下"。
/// 注意它返回 i16，0x8000 那个值不能写成 i16 字面量，所以要按位再比。
fn keyDown(vk: usize) bool {
    const st = win32.GetKeyState(@intCast(vk));
    return (@as(u16, @bitCast(st)) & 0x8000) != 0;
}

test "takeover 死区警告只打一次，且仅在自绘标题栏时打" {
    App.g_warned_takeover_dead_zone = false;
    try std.testing.expect(App.shouldWarnTakeoverDeadZone(true));
    // 第二次同一帧/后续帧都不该再打
    try std.testing.expect(!App.shouldWarnTakeoverDeadZone(true));

    // 系统标题栏（self_draw=false）：压根没有死区，不打
    App.g_warned_takeover_dead_zone = false;
    try std.testing.expect(!App.shouldWarnTakeoverDeadZone(false));
    try std.testing.expect(!App.shouldWarnTakeoverDeadZone(true));
}
