//! 框架自带的 demo 界面。
//!
//! 原先这几页长在 `app.zig` 里：`App.Ui` 揣着一堆 `demo_*` 开关，`buildView`
//! 开头一路 `if` 分派，每页各自整页接管。代价是框架主干认识了 demo 的每一个
//! 字段——产品想裁掉 demo 就得进 `App` 里动手删。
//!
//! 这里把它翻过来：**demo 是框架的第一个外部消费方**。状态归 `Demo`，渲染走
//! `App.setViewHook` 的 `takeover` 整树接管——和 `main.zig` 里托盘 / 热键验收
//! 用的是同一条路。框架侧不再需要 demo 这个名字。
//!
//! 迁徙按页分批，每批都要能单独编译、单独看界面：
//!   1. grid  ✅ 只依赖主题，零状态
//!   2. text  ✅ 只借 App 的 `tv`（4 个 Text 实例，引擎资源）+ 一条分隔线
//!   3. io        要连 `io_*` / `drop_*` 七个字段一起搬，写入方在 askFile 与 WM_DROPFILES
//!   4. anim      要连 `anim*` 三个字段 + `anim_btn` 点击一起搬
//!   5. table / product  要一起摘走鼠标路由（拖宽、滚动条、IME）
//!   6. 主列表页 + 浮层      `Ui` 里的 demo 字段整体迁入本文件
//!
//! 注意：`App.setViewHook` 是整体替换，一个 hook 只有一个 `ctx`。所以
//! `ZFLY_DEMO_GRID` 与 `ZFLY_DEMO_TRAY` / `ZFLY_DEMO_HOTKEY` 同时开时，
//! 后装的那个会盖掉前一个（验收时分开开）。

const std = @import("std");
const scene = @import("scene/scene.zig");
const layout = @import("layout/layout.zig");
const theme = @import("theme.zig");
const app = @import("app.zig");
const animate = @import("animate.zig");
const widgets = @import("widgets/root.zig");
const view_ids = @import("ids.zig");
const text_edit = @import("text_edit.zig");
const dialog = @import("win32/dialog.zig");
const drop = @import("win32/drop.zig");

/// 单调毫秒钟（kernel32）。`app.zig` 里有一份同名声明；`extern` 只是链接声明，
/// 两处写不会产生两份实现。用 GetTickCount64 而不是 std.time：前者跨休眠也单调。
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;

pub const Demo = struct {
    /// 宿主 App。只借引擎资源（`tv`：四个 Text 实例）和配置，不借它的界面状态。
    host: *app.App,

    /// `ZFLY_DEMO_GRID=1`：布局验收页（网格 / 流内绝对定位 / 自动外边距）
    grid_on: bool = false,
    /// `ZFLY_DEMO_TEXT=1`：文字渲染管线对比页（列 = 覆盖率管线，行 = 场景）
    text_on: bool = false,
    /// `ZFLY_DEMO_ANIM=1`：动画验收页（补间 + 按需计时器）
    anim_on: bool = false,

    // 补间状态。和 `app.zig` 老代码里的 `Ui.anim*` 是同一套 `animate.Track`，
    // 只是所有权换到了这边：谁画这一页，谁就管它的进度和计时器。
    anim: animate.Track = .{ .tw = .{ .from = 0, .to = 0, .dur_ms = 0 } },
    anim_now: u64 = 0,
    /// `api.setTimer` 返回的句柄（≥100）；0 = 计时器没开
    anim_timer: usize = 0,
    /// `ZFLY_DEMO_ANIM_AUTORUN=1`：建完第一帧就自己跑一次补间。
    /// 给无鼠标的自动化验收用（agent shell 起不了前台窗口，PostMessage 点不动）。
    anim_autorun: bool = false,
    anim_autorun_fired: bool = false,

    /// `ZFLY_DEMO_IO=1`：文件对话框 + 拖放收文件
    io_on: bool = false,
    /// 选中的路径（`io_is_save` 区分打开/保存）。只用来显示：框架不落盘、不留引用。
    io_len: usize = 0,
    io_path: [512]u8 = undefined,
    io_is_save: bool = false,
    /// 最近一次拖放进来的文件数 + 第一个路径
    drop_n: usize = 0,
    drop_len: usize = 0,
    drop_path: [260]u8 = undefined,

    /// `ZFLY_DEMO_TABLE=1`：表格交互验收页（拖宽 / 排序 / 格内控件）
    table_on: bool = false,
    /// 列宽。`Table.draw` 直接拿它的指针当 `widths`，所以必须是稳定地址的字段。
    /// 这一格只读不改；拖宽（下一格）写在 `onEvent` 的 drag 分支里。
    tbl_w: [4]f32 = .{ 300, 100, 170, 90 },
    /// 排序状态（列 + 方向）；点表头翻转
    tbl_sort: ?widgets.table.Sort = null,
    /// 最后一列的勾选框状态，按"当前显示顺序下的行号"索引
    tbl_checks: [8]bool = @splat(false),
    /// 勾选框的读屏名：取这一行的文件名（字面量，静态）
    tbl_names: [8][]const u8 = @splat(""),
    /// 表比视口宽时的横向滚动量。这一格恒 0：横条画出来，还拖不动。
    tbl_scroll: f32 = 0,
    /// 本帧的 hover id。`Table.cell_fn` 的 thunk 拿不到 `ViewApi`，
    /// 所以建树前先读一次存这儿，勾选框自己判断亮的。
    cur_hover: ?u32 = null,

    /// 上一帧表格节点的指针。建树时布局还没跑、拿不到当帧矩形，所以先存节点，
    /// 下一帧开头读它的 `rect` —— 和框架"帧末解算、下一帧给鼠标路由用"完全等价。
    tbl_pending: ?*scene.Node = null,
    /// 表格矩形（x/y/w/h）。几何命中（列边界 ±4px）全靠它。
    tbl_rect: [4]f32 = .{ 0, 0, 0, 0 },
    /// 视口宽 / 内容宽。建树时算一次存着，拖动时不用重算。
    tbl_view_w: f32 = 0,
    tbl_content_w: f32 = 0,
    /// 底部横条的轨道矩形（同上，延迟一帧）
    tbl_h_pending: ?*scene.Node = null,
    tbl_h_track: [4]f32 = .{ 0, 0, 0, 0 },
    /// 按下时相对滑块的偏移（点轨道空白则为 0）
    tbl_h_grab: f32 = 0,
    tbl_h_drag: bool = false,
    /// 正在拖的列（`null` = 没在拖）；`tbl_div_off` 是按下点相对列边界的偏移
    tbl_div_drag: ?usize = null,
    tbl_div_off: f32 = 0,

    /// `ZFLY_DEMO_TOAST=1`：底部弹一条 Toast（只看控件长什么样）。
    /// 这类验收**不接管整树**，是叠在框架默认视图上的一层浮层。
    toast_on: bool = false,
    /// `ZFLY_DEMO_WIDGETS=1`：Modal + Select + TextField 一屏，同上只当浮层。
    widgets_on: bool = false,
    /// `ZFLY_DEMO_CONTROLS=1`：控件集一屏（Tab/勾选/单选/滑块/进度/表/菜单/Popover/虚拟列表）。
    controls_on: bool = false,

    /// 虚拟列表的滚动位置（DIP）。这一份原来是框架的 `ui.demo_vl_scroll`，
    /// 搬过来之后框架不再知道这屏存在，账只能 demo 自己记。
    vl_scroll: f32 = 40 * 32,
    /// 滑块拖拽中 / 按下点相对滑块的偏移
    vl_drag: bool = false,
    vl_grab: f32 = 0,
    /// 滚动条几何：轨道矩形、滑块矩形、视口高、最大滚动量。
    /// 这根条是**浮层节点**，`overlay` 那一刻还没解算，只能等 `after_solve` 当帧读。
    vl_track: [4]f32 = .{ 0, 0, 0, 0 },
    vl_thumb: [4]f32 = .{ 0, 0, 0, 0 },
    vl_view_h: f32 = 0,
    vl_max_scroll: f32 = 0,
    /// 当帧建出来的两个节点，`after_solve` 里读它们，读完清掉（arena 每帧重建，绝不能跨帧）
    vl_rail_pending: ?*scene.Node = null,
    vl_thumb_pending: ?*scene.Node = null,

    /// 从环境变量读一次开关。只读自己关心的那几个，框架侧不再碰这些名字。
    pub fn init(a: *app.App) Demo {
        var d: Demo = .{ .host = a };
        d.grid_on = app.envOn("ZFLY_DEMO_GRID");
        d.text_on = app.envOn("ZFLY_DEMO_TEXT");
        d.anim_on = app.envOn("ZFLY_DEMO_ANIM");
        d.anim_autorun = app.envOn("ZFLY_DEMO_ANIM_AUTORUN");
        d.io_on = app.envOn("ZFLY_DEMO_IO");
        d.table_on = app.envOn("ZFLY_DEMO_TABLE");
        d.toast_on = app.envOn("ZFLY_DEMO_TOAST");
        d.widgets_on = app.envOn("ZFLY_DEMO_WIDGETS");
        d.controls_on = app.envOn("ZFLY_DEMO_CONTROLS");
        return d;
    }

    /// 有没有任何一页要接管。全关时不装 hook，框架走自己的默认视图。
    pub fn active(self: *const Demo) bool {
        return self.grid_on or self.text_on or self.anim_on or self.io_on or self.table_on or
            self.toast_on or self.widgets_on or self.controls_on;
    }

    /// 装到 `App.setViewHook` 上的那一个 hook。
    pub fn hook(self: *Demo) app.App.ViewHook {
        // 浮层类验收（toast / 控件集）不接管整树——它们要叠在框架默认视图上。
        // 只有真有一页要整页画时才给 takeover，否则会把主界面顶成一片空白。
        const page_on = self.grid_on or self.text_on or self.anim_on or self.io_on or self.table_on;
        return .{
            .ctx = self,
            .takeover = if (page_on) takeover else null,
            .on_event = onEvent,
            .overlay = onOverlay,
            .after_solve = afterSolve,
        };
    }

    fn takeover(ctx: ?*anyopaque, api: *app.App.ViewApi) void {
        const self: *Demo = @ptrCast(@alignCast(ctx.?));
        const sc = api.scene orelse return;
        const s = api.scale;
        // 顺序与原 `buildView` 的分派保持一致：text 在最前，grid 在最后
        if (self.text_on) {
            buildText(self, api, sc, s) catch |e| logFail("buildText", e);
            return;
        }
        if (self.anim_on) {
            buildAnim(self, api, sc, s) catch |e| logFail("buildAnim", e);
            return;
        }
        if (self.io_on) {
            buildIo(self, api, sc, s) catch |e| logFail("buildIo", e);
            return;
        }
        if (self.table_on) {
            buildTable(self, api, sc, s) catch |e| logFail("buildTable", e);
            return;
        }
        if (self.grid_on) {
            buildGrid(api, sc, s) catch |e| logFail("buildGrid", e);
            return;
        }
    }
};

fn logFail(comptime what: []const u8, e: anyerror) void {
    std.debug.print("[demo] " ++ what ++ " 失败: {}\n", .{e});
}

/// 注入点②：普通树已经布局完、浮层求解之前。
/// 表格要靠真实矩形做几何命中（列分隔线不是节点，`hitTest` 给不出列号），
/// 但建树时布局还没跑；而场景 arena 每帧重建、节点指针不能跨帧留——
/// 只能在这一刻当帧取，取完就把数字存下来，下一帧的鼠标事件读这个数字。
fn onOverlay(ctx: ?*anyopaque, api: *app.App.ViewApi) void {
    const self: *Demo = @ptrCast(@alignCast(ctx.?));
    const sc = api.scene orelse return;
    const s = api.scale;
    if (self.tbl_pending) |n| {
        const r = n.box.rect;
        self.tbl_rect = .{ r.x, r.y, r.w, r.h };
    }
    if (self.tbl_h_pending) |n| {
        const r = n.box.rect;
        self.tbl_h_track = .{ r.x, r.y, r.w, r.h };
    }

    // 控件集验收：默认全关，开了才叠一层。顺序与原 `buildOverlays` 一致（toast → Modal）。
    if (self.toast_on) drawToast(api, sc, s) catch |e| logFail("drawToast", e);
    if (self.widgets_on) drawWidgets(api, sc, s) catch |e| logFail("drawWidgets", e);
    if (self.controls_on) drawControls(self, api, sc, s) catch |e| logFail("drawControls", e);
}

/// 注入点③：浮层也解算完了，所有 `rect` 才是最终的。
///
/// 虚拟列表那根滚动条是建在浮层里的，`overlay` 那一刻它的 `rect` 还是零。
/// 所以在 `overlay` 里只记节点指针，到这一刻当帧读成数字存下来，
/// 下一帧的鼠标事件（`.drag.start` / `.move` / LBUTTONUP）读这些数字。
/// 指针必须在本帧内用掉：场景 arena 每帧重建，跨帧存指针就是野指针（这一段踩过段错误）。
fn afterSolve(ctx: ?*anyopaque, _: *app.App.ViewApi) void {
    const self: *Demo = @ptrCast(@alignCast(ctx.?));
    if (self.vl_rail_pending) |n| {
        const r = n.box.rect;
        self.vl_track = .{ r.x, r.y, r.w, r.h };
        self.vl_rail_pending = null;
    }
    if (self.vl_thumb_pending) |n| {
        const r = n.box.rect;
        self.vl_thumb = .{ r.x, r.y, r.w, r.h };
        self.vl_thumb_pending = null;
    }
}

/// `ZFLY_DEMO_TOAST=1`：底部弹一条 Toast（控件集第 4 件）。
fn drawToast(api: *app.App.ViewApi, sc: *scene.Scene, s: f32) !void {
    const th = api.cfg().theme;
    _ = try (widgets.Toast{
        .text = "控件集：Button / Toggle / Segmented / Row / Toast",
        .style = .{ .bg = th.card, .fg = th.ink, .edge = th.border },
    }).draw(sc, api, s);
}

/// `ZFLY_DEMO_WIDGETS=1`：一个 Modal，里面放 TextField + Select（列表是它自己的浮层）。
/// 原来长在框架的 `buildOverlays` 里，只为看一眼控件长什么样、顺带确认浮层叠浮层的 z 序。
fn drawWidgets(api: *app.App.ViewApi, sc: *scene.Scene, s: f32) !void {
    const th = api.cfg().theme;
    const ink = th.ink;
    const size = api.size();
    const cw: f32 = @floatFromInt(size[0]);
    const ch: f32 = @floatFromInt(size[1]);

    const mst = widgets.ModalStyle{ .bg = th.card, .edge = th.border, .title = ink };
    const md = widgets.Modal{
        .id = 4200,
        .title = "控件集：Modal / Select / TextField",
        .style = mst,
        .want_w = 420,
        .want_h = 232,
    };
    const panel = try md.draw(sc, s, cw, ch);

    var edemo = text_edit.Editor{};
    edemo.setText("zfly · 控件集可以直接用");
    _ = try (widgets.TextField{
        .id = 4203,
        .editor = &edemo,
        .style = .{
            .bg = th.input_bg,
            .bg_focus = th.input_focus,
            .edge = th.border,
            .edge_focus = th.accent,
            .fg = ink,
            .placeholder = th.ink_faint,
        },
        .placeholder = "占位符",
        .focused = true,
        .width = 220,
    }).draw(sc, panel, s);

    const sel_st = widgets.SelectStyle{
        .bg = th.input_bg,
        .bg_hot = th.input_focus,
        .fg = ink,
        .fg_hot = ink,
        .edge = th.border,
        .popup_bg = th.input_bg,
        .popup_edge = th.border,
        .item_hot = th.input_focus,
        .item_on = th.accent,
    };
    _ = try (widgets.SelectField{
        .id = 4201,
        .label = "每页条数 · 20",
        .style = sel_st,
        .width = 220,
    }).drawWith(sc, panel, true, s);

    // 列表要浮层：用 place 反推字段位置（演示够用，真产品里读 refs 的 rect）
    const pr = widgets.modal.place(cw, ch, md.want_w * s, md.want_h * s, mst);
    const title_h: f32 = if (api.text()) |t| @floatFromInt(t.lineHeightI(700, mst.title_size * s)) else 20 * s;
    const fx = pr.x + mst.pad * s;
    // 面板里依次是：标题 / TextField / SelectField，字段的 y 要按这个顺序累
    const fy = pr.y + mst.pad * s + title_h + mst.gap * s + 30 * s + mst.gap * s;
    const lr = widgets.select.listPlace(fx, fy, 220 * s, sel_st.height * s, 4, sel_st, s, cw, ch);
    const items = [_][]const u8{ "每页 10 条", "每页 20 条", "每页 50 条", "每页 100 条" };
    _ = try (widgets.SelectList{
        .id_base = 4210,
        .items = &items,
        .active = 1,
        .style = sel_st,
    }).draw(sc, api, s, lr);
}

/// `ZFLY_DEMO_CONTROLS=1`：Checkbox / Radio / Slider / Progress / 表 / 菜单 / Popover /
/// 虚拟列表一屏看个够，并让滑块拿焦点，验证焦点环真的画在控件矩形外面。
///
/// 原来长在框架的 `buildOverlays` 里。搬过来之后框架不再知道这屏存在——
/// 几件事得自己接手：滚动位置（`vl_scroll`）、滑块拖拽（`vl_drag`）、
/// 滚动条几何（只能靠 `after_solve` 当帧读，见那个函数）。
fn drawControls(self: *Demo, api: *app.App.ViewApi, sc: *scene.Scene, s: f32) !void {
    const th = api.cfg().theme;
    const ink = th.ink;
    const size = api.size();
    const cw: f32 = @floatFromInt(size[0]);
    const ch: f32 = @floatFromInt(size[1]);

    const st2 = widgets.ModalStyle{ .bg = th.card, .edge = th.border, .title = ink };
    const md2 = widgets.Modal{
        .id = 4300,
        .title = "控件集：Checkbox / Radio / Slider / Progress",
        .style = st2,
        .want_w = 520,
        .want_h = 560,
    };
    const panel2 = try md2.draw(sc, s, cw, ch);
    const col = try sc.box(panel2, .{ .axis = .column, .gap = 12 * s }, .{ 0, 0, 0, 0 }, 0);

    // 标签栏：整条是一个停靠点，选中项下面压 2px 指示条
    _ = try (widgets.Tabs{
        .id_base = 4310,
        .items = &.{ "热门", "排行", "收藏", "历史" },
        .active = 1,
    }).draw(sc, col, api, s);

    _ = try (widgets.Checkbox{ .id = 4301, .label = "自动播放下一集", .state = .on }).draw(sc, col, api, s);
    _ = try (widgets.Checkbox{ .id = 4302, .label = "记住播放位置" }).draw(sc, col, api, s);
    _ = try (widgets.Checkbox{ .id = 4303, .label = "全选（mixed 态）", .state = .mixed }).draw(sc, col, api, s);
    _ = try (widgets.Radio{ .id = 4304, .label = "跟随系统", .on = true }).draw(sc, col, api, s);
    _ = try (widgets.Radio{ .id = 4305, .label = "始终深色" }).draw(sc, col, api, s);
    _ = try (widgets.Slider{ .id = 4306, .value = 0.35, .width = 320 }).draw(sc, col, api, s);
    _ = try (widgets.Progress{ .value = 0.62, .width = 320 }).draw(sc, col, s);
    _ = try (widgets.Progress{ .value = -1, .width = 320 }).draw(sc, col, s);

    // 表格的验收：定宽三列 + 选中行 + 斑马纹
    const tcols = [_]widgets.TableColumn{
        .{ .title = "标题", .width = 260 },
        .{ .title = "时长", .width = 70 },
        .{ .title = "状态", .width = 70 },
    };
    const trows = [_]widgets.TableRow{
        .{ .cells = &.{ "第十三个南京大屠杀死难者国家公祭日", "12:41", "已看" } },
        .{ .cells = &.{ "为什么很多老游戏经得起重玩", "18:02", "未看" } },
        .{ .cells = &.{ "从零写一个 GPU UI 框架", "42:15", "在看" } },
        .{ .cells = &.{ "薛定谔的猫到底死没死", "09:33", "未看" } },
    };
    _ = try (widgets.Table{
        .id_base = 4340,
        .cols = &tcols,
        .rows = &trows,
        .selected = 1,
    }).draw(sc, col, api, s);

    // 焦点环的验收：把焦点给滑块，且按"键盘来的"处理。
    // 只在没焦点时抢一次——否则每帧重置，按 Tab 也看不出焦点在走。
    if (api.focused() == null) api.setFocus(4306, true);

    // 菜单的验收：贴在面板右侧，带快捷键、分隔线、勾选位和禁用项
    const mitems = [_]widgets.menu.Item{
        .{ .label = "播放 / 暂停", .shortcut = "Space" },
        .{ .label = "上一集", .shortcut = "PgUp" },
        .{ .label = "下一集", .shortcut = "PgDn" },
        .{ .label = "", .kind = .separator },
        .{ .label = "显示侧栏", .checked = true },
        .{ .label = "复制链接", .shortcut = "Ctrl+C" },
        .{ .label = "不可用项", .enabled = false },
    };
    const ms = widgets.MenuStyle{ .bg = th.card, .edge = th.border, .hot_bg = th.row_hover, .fg = ink };
    const mh = widgets.menu.height(&mitems, ms, s);
    const mw = ms.width * s;
    const pr2 = widgets.modal.place(cw, ch, md2.want_w * s, md2.want_h * s, st2);
    const mr = widgets.menu.place(pr2.x + pr2.w + 12 * s, pr2.y + 40 * s, 0, mw, mh, cw, ch, ms, s);
    const mn = try widgets.menu.draw(sc, &mitems, 4330, mr, 4, ms, s);
    sc.solveOverlayOne(mn, cw);

    // 锚点浮层的验收：挂在菜单左下方（菜单在右侧），侧面空间不够会自己翻
    const pst = widgets.PopoverStyle{ .bg = th.card, .edge = th.border };
    const pw = 240 * s;
    const ph = 92 * s;
    const prr = widgets.popover.place(mr.x, mr.y, mr.w, mr.h, pw, ph, cw, ch, .auto, pst, s);
    const po = try widgets.popover.draw(sc, prr, pst, s);
    _ = try sc.label(po.body, .{}, "Popover：随便塞内容", 13 * s, ink, 600, false);
    _ = try sc.label(po.body, .{}, "位置是算出来的：贴边翻向、夹屏。", 12 * s, th.ink_faint, 400, false);
    sc.solveOverlayOne(po.panel, cw);

    // 虚拟列表的验收：5000 行只建可见的十来行（上下用占位撑出总高），
    // 滚到第 40 行附近，能看出"行号连续、内容对得上"就说明区间算对了。
    const vst = widgets.PopoverStyle{ .bg = th.card, .edge = th.border, .pad = 12 };
    const vr = widgets.popover.place(24 * s, 70 * s, 1, 1, 340 * s, 500 * s, cw, ch, .down, vst, s);
    const vp = try widgets.popover.draw(sc, vr, vst, s);
    _ = try sc.label(vp.body, .{}, "虚拟列表：5000 行 / 只建可见 18 行", 13 * s, ink, 600, false);
    var bout = widgets.vlist.BarOut{};
    const vl = widgets.VirtualList{
        .id_base = 4400,
        .count = 5000,
        .scroll = self.vl_scroll * s,
        .selected = 42,
        .bar_ids = .{ .track = view_ids.vl_track, .thumb = view_ids.vl_thumb },
        .bar_out = &bout,
        .bar_drag = self.vl_drag,
        .style = .{
            .row_h = 32,
            .view_h = 384,
            .radius = 6,
            .row_bg_hot = th.row_hover,
            .row_bg_sel = th.focus,
            .bar = .{ .thumb = elevate(th.ink_faint, 0.18) },
        },
    };
    const VCtx = struct {
        s: f32,
        ink: [4]f32,
        dim: [4]f32,
        fn row(c: @This(), sc2: *scene.Scene, node: *scene.Node, i: usize, hot: bool, sel: bool) !void {
            _ = hot;
            const no = try std.fmt.allocPrint(sc2.arena, "{d:>4}", .{i + 1});
            _ = try sc2.label(node, .{ .width = 52 * c.s, .pad = .{ 10 * c.s, 0, 0, 0 } }, no, 12 * c.s, c.dim, 400, false);
            const ev = try std.fmt.allocPrint(sc2.arena, "第 {d} 集 · 这一行是建出来的", .{i + 1});
            _ = try sc2.label(node, .{ .grow = 1 }, ev, 13 * c.s, if (sel) .{ 0.98, 0.98, 1, 1 } else c.ink, if (sel) 600 else 400, false);
        }
    };
    const vctx = VCtx{ .s = s, .ink = ink, .dim = th.ink_faint };
    _ = try vl.draw(sc, vp.body, api, s, vctx, VCtx.row);
    const vrg = vl.range(s);
    const vnote = try std.fmt.allocPrint(sc.arena, "range = [{d}, {d})  共 {d} 行", .{ vrg.first, vrg.last, vrg.len() });
    _ = try sc.label(vp.body, .{}, vnote, 11 * s, th.ink_faint, 400, false);
    sc.solveOverlayOne(vp.panel, cw);

    // 滚动条的两个节点交给 `after_solve` 去读矩形（这一刻它们还没解算）；
    // 视口高 / 最大滚动量是数字，现在就能拿走。
    self.vl_rail_pending = bout.rail;
    self.vl_thumb_pending = bout.thumb;
    self.vl_view_h = bout.view_h;
    self.vl_max_scroll = bout.max_scroll;
}

/// 亮度微调：rgb 各加 `amt` 后夹到 1，alpha 原样。
/// （`app.zig` 里有一份同名同义的老实现，主列表页还没搬完之前两边并存；
/// 等第 6 批搬完再统一收敛到一个地方。）
fn elevate(c: [4]f32, amt: f32) [4]f32 {
    return .{
        @min(1, c[0] + amt),
        @min(1, c[1] + amt),
        @min(1, c[2] + amt),
        c[3],
    };
}

/// 1px 分隔线。原来挂在 `App` 上但根本没用 `self`，搬出来当纯函数。
fn separator(sc: *scene.Scene, page: *scene.Node, s: f32) !void {
    _ = try sc.box(page, .{ .height = @max(1, s) }, .{ 1, 1, 1, 0.06 }, 0);
}

// ---------------------------------------------------------------------------
// 文字管线对比页：列 = 覆盖率管线，行 = 典型场景
// ---------------------------------------------------------------------------

fn buildText(_: *Demo, api: *app.App.ViewApi, sc: *scene.Scene, s: f32) !void {
    const th = api.cfg().theme;
    const page = try sc.box(sc.root, .{
        .axis = .column,
        .pad = .{ 24 * s, 20 * s, 24 * s, 20 * s },
        .cross_align = .stretch,
    }, th.card, 0);

    _ = try sc.label(page, .{ .height = 32 * s }, "文字管线对比 · 多场景", 20 * s, th.ink, 600, false);
    _ = try sc.label(page, .{ .height = 22 * s }, "Microsoft YaHei UI · 列=覆盖率管线，行=典型场景；同格同文同色", 11 * s, th.ink_dim, 400, false);
    _ = try sc.box(page, .{ .height = 10 * s }, .{ 0, 0, 0, 0 }, 0);

    const col_lbl = [4][]const u8{ "恒等（原）", "P1 gamma2", "P2 膨胀", "P3 轮廓" };
    const lw: f32 = 104 * s;
    const cw: f32 = 252 * s;
    const gap: f32 = 8 * s;

    // 列头
    const head = try sc.box(page, .{ .axis = .row, .gap = gap, .height = 26 * s }, .{ 0, 0, 0, 0 }, 0);
    _ = try sc.label(head, .{ .width = lw, .height = 26 * s }, "场景", 11 * s, th.ink_dim, 600, false);
    for (col_lbl) |t| {
        _ = try sc.label(head, .{ .width = cw, .height = 26 * s }, t, 11 * s, th.ink_dim, 600, false);
    }
    try separator(sc, page, s);

    const Row = struct { name: []const u8, txt: []const u8, size: f32, weight: u16, dim: bool };
    const rows = [_]Row{
        .{ .name = "标题 21/600", .txt = "第十三个", .size = 21, .weight = 600, .dim = false },
        .{ .name = "小节 17/600", .txt = "公祭日 12:41", .size = 17, .weight = 600, .dim = false },
        .{ .name = "正文 13/400", .txt = "从零写一个 UI 框架", .size = 13, .weight = 400, .dim = false },
        .{ .name = "拉丁 13/400", .txt = "Quick brown fox", .size = 13, .weight = 400, .dim = false },
        .{ .name = "数字 13/400", .txt = "4,567 · 42:15", .size = 13, .weight = 400, .dim = false },
        .{ .name = "小字 11/400", .txt = "hinting 关掉之后", .size = 11, .weight = 400, .dim = true },
        .{ .name = "标签 12/600", .txt = "已看", .size = 12, .weight = 600, .dim = false },
    };

    for (rows) |r| {
        const row = try sc.box(page, .{ .axis = .row, .gap = gap, .height = 30 * s }, .{ 0, 0, 0, 0 }, 0);
        _ = try sc.label(row, .{ .width = lw, .height = 30 * s }, r.name, 10.5 * s, th.ink_dim, 400, false);
        const col = if (r.dim) th.ink_dim else th.ink;
        for (0..4) |i| {
            const b = try sc.label(row, .{ .width = cw, .height = 30 * s }, r.txt, r.size * s, col, r.weight, false);
            // 每个格子挂到各自的 Text 实例：图集共用一张，只换覆盖率管线
            if (api.textVariant(i)) |t| {
                b.text_alt = t;
                b.box.ctx = @ptrCast(t);
            }
        }
        try separator(sc, page, s);
    }
}

// ---------------------------------------------------------------------------
// 动画验收页：补间 + 按需计时器
// ---------------------------------------------------------------------------

/// 补间计时器周期（ms）。与原来 `app.zig` 里的 `anim_frame_ms` 一致。
const anim_frame_ms: u32 = 16;

/// 点击「跑一段」：从当前值补间到 85%，420ms；计时器没开就开一个。
/// 打断也安全——`Track.start` 以当前值为起点重新起跑，不跳。
fn startAnim(self: *Demo, api: *app.App.ViewApi) void {
    self.anim_now = GetTickCount64();
    const cur = self.anim.value(self.anim_now);
    self.anim.start(self.anim_now, cur, 0.85, 420);
    if (self.anim_timer == 0) self.anim_timer = api.setTimer(anim_frame_ms);
    api.requestFrame();
    std.debug.print("[demo] anim start {d:.3} → 0.85 (420ms)\n", .{cur});
}

/// 计时器每拍：推进补间、请求一帧；走完立刻注销计时器（静止时零唤醒）。
fn animTick(self: *Demo, api: *app.App.ViewApi) void {
    self.anim_now = GetTickCount64();
    const alive = self.anim.step(self.anim_now);
    api.requestFrame();
    if (!alive and self.anim_timer != 0) {
        api.killTimer(self.anim_timer);
        self.anim_timer = 0;
        std.debug.print("[demo] anim done value={d:.3}\n", .{self.anim.value(self.anim_now)});
    }
}

/// 事件：只认自己那两类（本页按钮的点击、自己的计时器句柄），其余不认领。
/// 计时器走公开的 `ViewApi.setTimer` 拿句柄——框架的 `WM_TIMER` 会把非内建 id
/// 转给 `ViewHook.on_event`，所以这一页不需要框架开任何口子。
fn onEvent(ctx: ?*anyopaque, api: *app.App.ViewApi, ev: *const app.App.Event) bool {
    const self: *Demo = @ptrCast(@alignCast(ctx.?));
    switch (ev.*) {
        .click => |i| {
            if (self.anim_on and i == view_ids.anim_btn) {
                startAnim(self, api);
                return true;
            }
            if (self.io_on and (i == view_ids.open_btn or i == view_ids.save_btn)) {
                pickFile(self, api, i == view_ids.save_btn);
                return true;
            }
            if (self.table_on) {
                // 表头：点一次按该列升序，同列再点翻方向
                if (i >= view_ids.tbl_head_base and i < view_ids.tbl_head_base + 4) {
                    const col: usize = i - view_ids.tbl_head_base;
                    self.tbl_sort = if (self.tbl_sort) |sv| blk: {
                        if (sv.col == col) break :blk .{ .col = col, .asc = !sv.asc };
                        break :blk .{ .col = col, .asc = true };
                    } else .{ .col = col, .asc = true };
                    return true;
                }
                // 格内勾选框：翻转
                if (i >= view_ids.tbl_check_base and i < view_ids.tbl_check_base + self.tbl_checks.len) {
                    const r: usize = i - view_ids.tbl_check_base;
                    self.tbl_checks[r] = !self.tbl_checks[r];
                    return true;
                }
                // 列分隔线不是节点、点它不该当"点内容"，吞掉
                if (i >= view_ids.tbl_div_base and i < view_ids.tbl_div_base + 4) return true;
                // 底部横条同上
                if (i == view_ids.tbl_h_track or i == view_ids.tbl_h_thumb) return true;
            }
            return false;
        },
        .drag => |dg| {
            // 控件集那屏的虚拟列表滚动条：拖滑块 / 点轨道翻页。
            // 认领了框架就不再碰这条手势（`drag_claimed`），也不会补 click。
            if (self.controls_on) switch (dg.phase) {
                .start => {
                    if (dg.sid == view_ids.vl_thumb and self.vl_track[2] > 0) {
                        self.vl_drag = true;
                        self.vl_grab = dg.y - self.vl_thumb[1];
                        return true;
                    }
                    if (dg.sid == view_ids.vl_track and self.vl_track[2] > 0) {
                        const sc2 = api.scale;
                        const bar = widgets.Scrollbar{
                            .track_h = self.vl_view_h,
                            .view = self.vl_view_h,
                            .content = self.vl_view_h + self.vl_max_scroll,
                            .offset = self.vl_scroll * sc2,
                        };
                        self.vl_scroll = bar.pageTo(sc2, dg.y - self.vl_track[1]) / sc2;
                        // 翻页 = 整片内容换位置，脏区不够，得整帧重画
                        api.markFullRedraw();
                        api.requestFrame();
                        return true;
                    }
                },
                .move => {
                    if (self.vl_drag) {
                        const sc2 = api.scale;
                        const bar = widgets.Scrollbar{
                            .track_h = self.vl_view_h,
                            .view = self.vl_view_h,
                            .content = self.vl_view_h + self.vl_max_scroll,
                        };
                        self.vl_scroll = bar.offsetAt(sc2, dg.y - self.vl_grab - self.vl_track[1]) / sc2;
                        api.markFullRedraw();
                        api.requestFrame();
                        return true;
                    }
                },
                .end => {
                    const was = self.vl_drag;
                    self.vl_drag = false;
                    if (was) return true;
                },
            };
            if (!self.table_on) return false;
            switch (dg.phase) {
                .start => {
                    // 列分隔线不是节点，只能按几何命中：表头带内 + 列边界 ±4px。
                    // 认领了就整条手势归这边，框架不再动它自己那套 tbl_* 状态。
                    if (self.tbl_rect[2] > 0 and
                        dg.y >= self.tbl_rect[1] and dg.y <= self.tbl_rect[1] + 34 * api.scale)
                    {
                        const xr = dg.x - self.tbl_rect[0];
                        var acc: f32 = 0;
                        for (self.tbl_w, 0..) |wv, k| {
                            acc += wv * api.scale;
                            if (@abs(xr - acc) <= 4 * api.scale) {
                                self.tbl_div_drag = k;
                                self.tbl_div_off = xr - acc;
                                return true;
                            }
                        }
                    }
                    // 底部横条：按滑块拖（记抓取偏移），按轨道空白直接跳
                    if ((dg.sid == view_ids.tbl_h_thumb or dg.sid == view_ids.tbl_h_track) and
                        self.tbl_h_track[2] > 0)
                    {
                        const off = dg.x - self.tbl_h_track[0];
                        self.tbl_h_grab = if (dg.sid == view_ids.tbl_h_thumb)
                            off - hbar(self).thumbAt(api.scale)
                        else
                            0;
                        self.tbl_h_drag = true;
                        scrollH(self, api, dg.x);
                        return true;
                    }
                    return false;
                },
                .move => {
                    if (self.tbl_div_drag) |col| {
                        if (col < self.tbl_w.len) {
                            self.tbl_w[col] = widgets.table.resizeWidth(
                                api.scale,
                                &self.tbl_w,
                                col,
                                dg.x - self.tbl_rect[0] - self.tbl_div_off,
                                44,
                            );
                            // 列宽一变整片重排，脏区不够用
                            api.markFullRedraw();
                            api.requestFrame();
                        }
                        return true;
                    }
                    if (self.tbl_h_drag) {
                        scrollH(self, api, dg.x);
                        return true;
                    }
                    return false;
                },
                .end => {
                    const was_div = self.tbl_div_drag != null;
                    const was_h = self.tbl_h_drag;
                    self.tbl_div_drag = null;
                    self.tbl_h_drag = false;
                    return was_div or was_h;
                },
            }
        },
        .drop => |d| {
            // 认领即接管：框架不再打自己的那行、也不走 App.onDrop，回调之后自己 DragFinish
            if (self.io_on) {
                onDrop(self, api, d.hdrop);
                return true;
            }
            return false;
        },
        .timer => |h| {
            if (self.anim_timer != 0 and h == self.anim_timer) {
                animTick(self, api);
                return true;
            }
            return false;
        },
        else => return false,
    }
}

fn buildAnim(self: *Demo, api: *app.App.ViewApi, sc: *scene.Scene, s: f32) !void {
    const th = api.cfg().theme;
    self.anim_now = GetTickCount64();
    // 无鼠标验收：第一帧建完就把补间踢起来，之后每拍靠自己的计时器推进。
    if (self.anim_autorun and !self.anim_autorun_fired) {
        self.anim_autorun_fired = true;
        startAnim(self, api);
    }
    const page = try sc.box(sc.root, .{
        .axis = .column,
        .pad = .{ 24 * s, 20 * s, 24 * s, 20 * s },
        .gap = 10 * s,
        .cross_align = .stretch,
    }, th.card, 0);

    _ = try sc.label(page, .{ .height = 30 * s }, "动画 · 补间 + 按需计时器", 19 * s, th.ink, 600, false);
    _ = try sc.label(page, .{ .height = 20 * s }, "animate.zig 是纯逻辑（缓动/补间/轨道）；App 只在有补间时开 16ms 计时器，跑完 KillTimer", 11 * s, th.ink_dim, 400, false);

    const row = try sc.box(page, .{ .axis = .row, .gap = 10 * s, .height = 32 * s }, .{ 0, 0, 0, 0 }, 0);
    const btn = try sc.box(row, .{
        .axis = .row,
        .width = 160 * s,
        .height = 30 * s,
        .cross_align = .center,
        .main_align = .center,
    }, elevate(th.card, 0.08), 6);
    btn.hit_id = view_ids.anim_btn;
    btn.tabbable = true;
    _ = try sc.label(btn, .{}, "跑一段（→85%）", 12 * s, th.ink, 400, false);

    const pct = self.anim.value(self.anim_now);
    _ = try (widgets.Progress{
        .value = pct,
        .width = 420,
    }).draw(sc, page, s);

    var line: [64]u8 = undefined;
    const txt = std.fmt.bufPrint(&line, "当前 {d:.1}%（计时器 {s}）", .{
        pct * 100,
        if (self.anim_timer != 0) "在跑" else "已停",
    }) catch "…";
    _ = try sc.label(page, .{ .height = 20 * s }, txt, 12 * s, th.ink, 400, false);
    _ = try sc.label(page, .{ .height = 20 * s }, "打断也安全：每次都从当前值起跑（Tween.restart），不会跳", 10.5 * s, th.ink_faint, 400, false);
}

// ---------------------------------------------------------------------------
// 文件对话框 + 拖放验收页：按钮走 comdlg32，拖进来走 Event.drop
// ---------------------------------------------------------------------------

/// 「打开文件…」/「保存到…」：弹原生对话框（模态，阻塞到用户选完）。
/// 选中路径留在 `io_path`，页面只显示；框架不替调用方记路径。
fn pickFile(self: *Demo, api: *app.App.ViewApi, save: bool) void {
    const filters = [_]dialog.Filter{
        .{ .name = "文本 (*.txt)", .pattern = "*.txt" },
        .{ .name = "所有文件", .pattern = "*.*" },
    };
    const got = self.host.askFile(
        self.io_path[0..],
        if (save) .save else .open,
        if (save) "zfly：保存到" else "zfly：打开文件",
        &filters,
        "",
        "txt",
        .{},
    );
    if (got) |p| {
        self.io_len = p.len;
        self.io_is_save = save;
        std.debug.print("[demo] io {s}：{s}\n", .{ if (save) "保存" else "打开", p });
    } else {
        std.debug.print("[demo] io 取消\n", .{});
    }
    api.requestFrame();
}

/// 拖放落点：只留第一个路径做展示。
/// HDROP 只在这一条消息里有效——框架在 hook 认领之后立刻 `DragFinish`，
/// 所以这里读到的必须在这一趟读完，不能存句柄。
fn onDrop(self: *Demo, api: *app.App.ViewApi, h: std.os.windows.HANDLE) void {
    const n = drop.count(h);
    self.drop_n = n;
    self.drop_len = 0;
    if (n > 0) {
        if (drop.path(h, 0, &self.drop_path)) |p| self.drop_len = p.len;
    }
    std.debug.print("[demo] drop n={d} first={s}\n", .{ n, self.drop_path[0..self.drop_len] });
    api.requestFrame();
}

fn buildIo(self: *Demo, api: *app.App.ViewApi, sc: *scene.Scene, s: f32) !void {
    const th = api.cfg().theme;
    const page = try sc.box(sc.root, .{
        .axis = .column,
        .pad = .{ 24 * s, 20 * s, 24 * s, 20 * s },
        .gap = 10 * s,
        .cross_align = .stretch,
    }, th.card, 0);

    _ = try sc.label(page, .{ .height = 30 * s }, "文件对话框 · 拖放收文件", 19 * s, th.ink, 600, false);
    _ = try sc.label(page, .{ .height = 20 * s }, "两个按钮走 comdlg32 的 Get{Open,Save}FileNameW；把文件拖进窗口 = WM_DROPFILES → Event.drop", 11 * s, th.ink_dim, 400, false);

    const row = try sc.box(page, .{ .axis = .row, .gap = 10 * s, .height = 32 * s }, .{ 0, 0, 0, 0 }, 0);
    const btns = [_]struct { id: u32, label: []const u8 }{
        .{ .id = view_ids.open_btn, .label = "打开文件…" },
        .{ .id = view_ids.save_btn, .label = "保存到…" },
    };
    for (btns) |b| {
        const btn = try sc.box(row, .{
            .axis = .row,
            .width = 120 * s,
            .height = 30 * s,
            .cross_align = .center,
            .main_align = .center,
        }, elevate(th.card, 0.08), 6);
        btn.hit_id = b.id;
        btn.tabbable = true;
        _ = try sc.label(btn, .{}, b.label, 12 * s, th.ink, 400, false);
    }

    var line: [640]u8 = undefined;
    const txt = if (self.io_len > 0)
        std.fmt.bufPrint(&line, "{s}：{s}", .{
            if (self.io_is_save) "保存" else "打开",
            self.io_path[0..self.io_len],
        }) catch "（路径太长，显示不下）"
    else if (self.drop_n > 0)
        std.fmt.bufPrint(&line, "拖进来 {d} 个文件，第一个：{s}", .{
            self.drop_n, self.drop_path[0..self.drop_len],
        }) catch "（路径太长，显示不下）"
    else
        "还没选过文件，也没拖进来过";
    _ = try sc.label(page, .{ .height = 20 * s }, txt, 12 * s, th.ink, 400, false);
    _ = try sc.label(page, .{ .height = 20 * s }, "路径只在这里显示：框架不落盘、也不留引用（HDROP 回调后立刻 DragFinish）", 10.5 * s, th.ink_faint, 400, false);
}

// ---------------------------------------------------------------------------
// 布局验收页：网格轨道 / 流内绝对定位 / 自动外边距
// ---------------------------------------------------------------------------

fn buildGrid(api: *app.App.ViewApi, sc: *scene.Scene, s: f32) !void {
    const th = api.cfg().theme;
    const none = [4]f32{ 0, 0, 0, 0 };

    const page = try sc.box(sc.root, .{
        .axis = .column,
        .pad = .{ 20 * s, 16 * s, 20 * s, 16 * s },
        .gap = 12 * s,
    }, th.card, 0);

    // 标题行：右端按钮靠 margin_auto 推到底
    const head = try sc.box(page, .{ .axis = .row, .height = 32 * s, .cross_align = .center, .gap = 10 * s }, none, 0);
    _ = try sc.label(head, .{ .height = 32 * s }, "设置 · 账户", 20 * s, th.ink, 600, false);
    const save = try sc.box(head, .{
        .axis = .row,
        .height = 32 * s,
        .pad = .{ 16 * s, 0, 16 * s, 0 },
        .cross_align = .center,
        .margin_auto = true,
    }, th.accent, 8 * s);
    _ = try sc.label(save, .{ .height = 32 * s }, "保存", 13 * s, .{ 1, 1, 1, 1 }, 600, false);

    // 外层：两列等分；横幅与底栏跨两列
    const cols2 = [_]layout.grid.Track{ .{ .fr = 1 }, .{ .fr = 1 } };
    const body = try sc.box(page, .{ .display = .grid, .cols = &cols2, .gap = 14 * s }, none, 0);

    // 横幅（跨两列）
    const banner = try sc.box(body, .{
        .col = 0,
        .row = 0,
        .col_span = 2,
        .axis = .column,
        .pad = .{ 14 * s, 12 * s, 14 * s, 12 * s },
        .gap = 4 * s,
    }, elevate(th.accent, -0.80), 10 * s);
    _ = try sc.label(banner, .{ .height = 20 * s }, "网格布局 · grid", 13 * s, th.ink, 600, false);
    _ = try sc.label(banner, .{}, "列由 fixed / fr / auto 三种轨道声明：标签列按最宽内容对齐，输入列吃掉剩余宽度。同一个声明同时管住表头和数据行，不用在两边各写一遍数字。", 12 * s, th.ink_dim, 400, true);

    // 左卡片：二列表单（auto 标签列 + fr 输入列）
    const cardA = try sc.box(body, .{
        .col = 0,
        .row = 1,
        .axis = .column,
        .pad = .{ 16 * s, 14 * s, 16 * s, 14 * s },
        .gap = 10 * s,
    }, elevate(th.card, -0.02), 12 * s);
    _ = try sc.label(cardA, .{ .height = 22 * s }, "账户信息", 14 * s, th.ink, 600, false);
    const form_cols = [_]layout.grid.Track{ .auto, .{ .fr = 1 } };
    const form = try sc.box(cardA, .{
        .display = .grid,
        .cols = &form_cols,
        .gap = 10 * s,
        .cross_align = .center,
    }, none, 0);
    const keys = [_][]const u8{ "名称", "邮箱", "角色", "密码" };
    const vals = [_][]const u8{ "Luckyme", "luckyme258@outlook.com", "管理员", "••••••••" };
    for (keys, 0..) |k, i| {
        _ = try sc.label(form, .{}, k, 12 * s, th.ink_dim, 400, false);
        const f = try sc.box(form, .{
            .axis = .row,
            .height = 32 * s,
            .pad = .{ 10 * s, 0, 10 * s, 0 },
            .cross_align = .center,
        }, elevate(th.card, -0.04), 8 * s);
        _ = f.outline(1 * s, elevate(th.card, 0.06));
        _ = try sc.label(f, .{ .height = 32 * s }, vals[i], 12 * s, th.ink, 400, false);
    }

    // 右卡片：三列等分
    const cardB = try sc.box(body, .{
        .col = 1,
        .row = 1,
        .axis = .column,
        .pad = .{ 16 * s, 14 * s, 16 * s, 14 * s },
        .gap = 10 * s,
    }, elevate(th.card, -0.02), 12 * s);
    _ = try sc.label(cardB, .{ .height = 22 * s }, "本周用量", 14 * s, th.ink, 600, false);
    const stat_cols = [_]layout.grid.Track{ .{ .fr = 1 }, .{ .fr = 1 }, .{ .fr = 1 } };
    const stats = try sc.box(cardB, .{ .display = .grid, .cols = &stat_cols, .gap = 8 * s }, none, 0);
    const nums = [_][]const u8{ "12", "48", "3.2" };
    const caps = [_][]const u8{ "会话", "文件", "GB" };
    for (nums, 0..) |num, i| {
        const cell = try sc.box(stats, .{
            .axis = .column,
            .pad = .{ 10 * s, 10 * s, 10 * s, 10 * s },
            .gap = 2 * s,
            .cross_align = .start,
        }, elevate(th.card, -0.05), 8 * s);
        _ = try sc.label(cell, .{ .height = 26 * s }, num, 18 * s, th.ink, 600, false);
        _ = try sc.label(cell, .{}, caps[i], 11 * s, th.ink_faint, 400, false);
    }

    // 底栏：绝对定位的角标不占流
    const tips = try sc.box(body, .{
        .col = 0,
        .row = 2,
        .col_span = 2,
        .axis = .column,
        .pad = .{ 14 * s, 12 * s, 14 * s, 12 * s },
        .gap = 4 * s,
    }, elevate(th.card, -0.03), 10 * s);
    _ = try sc.label(tips, .{}, "绝对定位的角标不占流：这段文字照样从左边起排、按宽度折行，角标自己贴在右上角，也不会把文字挤窄。", 12 * s, th.ink_dim, 400, true);
    const badge = try sc.box(tips, .{
        .pos = .absolute,
        .inset = .{ .right = 10 * s, .top = 8 * s },
        .axis = .row,
        .height = 20 * s,
        .pad = .{ 8 * s, 0, 8 * s, 0 },
        .cross_align = .center,
    }, th.accent_alt, 10 * s);
    _ = try sc.label(badge, .{ .height = 20 * s }, "NEW", 10 * s, .{ 0.06, 0.07, 0.09, 1 }, 700, false);
}

// ---------------------------------------------------------------------------
// 表格交互验收页：拖表头分隔线改列宽、点表头排序、最后一列勾选框
// ---------------------------------------------------------------------------

/// 这一格只搬"看"和"点"：
///   - 视图：标题 + 表 + 底部横条，与原 `buildTableDemo` 逐行对应
///   - 排序：点表头改 `tbl_sort`，插入排序在建树时现算（八行，够用）
///   - 勾选：`Table.cell_fn` 挂 `Checkbox`，点一下翻 `tbl_checks`
/// 拖宽和横滚要自己算几何命中（分隔线不是节点），下一格单独做。
fn buildTable(self: *Demo, api: *app.App.ViewApi, sc: *scene.Scene, s: f32) !void {
    const th = api.cfg().theme;
    // thunk 拿不到 api，hover 先存下来给勾选框判断亮
    self.cur_hover = api.hover();

    const page = try sc.box(sc.root, .{
        .axis = .column,
        .pad = .{ 24 * s, 20 * s, 24 * s, 20 * s },
        .gap = 10 * s,
        .cross_align = .stretch,
    }, th.card, 0);

    _ = try sc.label(page, .{ .height = 30 * s }, "表格交互 · 拖宽 / 排序 / 格内控件", 19 * s, th.ink, 600, false);
    _ = try sc.label(page, .{ .height = 20 * s }, "拖表头分隔线改列宽（命中 ±4px）；点表头按该列升/降序；最后一列是勾选框", 11 * s, th.ink_dim, 400, false);

    const names = [_][]const u8{
        "第十三个南京大屠杀死难者国家公祭日",
        "为什么很多老游戏经得起重玩",
        "从零写一个 GPU UI 框架",
        "薛定谔的猫到底死没死",
        "把 Windows 的字体渲染拆开看看",
        "论注释的保质期",
        "视频编码到底是什么",
        "老机器的第二次生命",
    };
    const sizes = [_][]const u8{ "12.4 MB", "8.1 MB", "3.7 MB", "5.2 MB", "1.9 MB", "640 KB", "22.8 MB", "9.6 MB" };
    const times = [_][]const u8{
        "2026-12-13 12:41",
        "2026-12-12 09:08",
        "2026-12-11 22:15",
        "2026-12-10 18:33",
        "2026-12-09 07:52",
        "2026-12-06 15:20",
        "2026-12-04 11:03",
        "2026-12-01 21:47",
    };
    const size_key = [_]f32{ 12.4, 8.1, 3.7, 5.2, 1.9, 0.64, 22.8, 9.6 };

    // 排序：行数就八行，插入排序足够；键按列取（名字/大小/时间）
    var order: [8]u8 = .{ 0, 1, 2, 3, 4, 5, 6, 7 };
    if (self.tbl_sort) |sv| {
        var i: usize = 1;
        while (i < order.len) : (i += 1) {
            var j = i;
            while (j > 0) {
                const a = order[j - 1];
                const b = order[j];
                const before = switch (sv.col) {
                    0 => std.mem.order(u8, names[b], names[a]) == .lt,
                    1 => size_key[b] < size_key[a],
                    2 => std.mem.order(u8, times[b], times[a]) == .lt,
                    else => false,
                };
                if (!before) break;
                order[j - 1] = b;
                order[j] = a;
                j -= 1;
            }
        }
        if (!sv.asc) {
            var lo: usize = 0;
            var hi: usize = order.len - 1;
            while (lo < hi) : ({
                lo += 1;
                hi -= 1;
            }) {
                const t2 = order[lo];
                order[lo] = order[hi];
                order[hi] = t2;
            }
        }
    }

    var cellbuf: [8][3][]const u8 = undefined;
    var trows: [8]widgets.TableRow = undefined;
    for (0..order.len) |i| {
        const r = order[i];
        cellbuf[i] = .{ names[r], sizes[r], times[r] };
        trows[i] = .{ .cells = &cellbuf[i] };
        // 读屏名字：勾选框本身没有可见 label，名字从这行文件名取
        self.tbl_names[i] = names[r];
    }

    const cols = [_]widgets.TableColumn{
        .{ .title = "名称", .width = 300 },
        .{ .title = "大小", .width = 100, .align_x = .end },
        .{ .title = "修改时间", .width = 170 },
        .{ .title = "已选", .width = 90, .align_x = .center },
    };

    const tbl = widgets.Table{
        .id_base = view_ids.tbl_row_base,
        .cols = &cols,
        .rows = trows[0..],
        .widths = &self.tbl_w,
        .header_id_base = view_ids.tbl_head_base,
        .divider_id_base = view_ids.tbl_div_base,
        .sort = self.tbl_sort,
        .cell_fn = tableCellThunk,
        .cell_ctx = self,
        .style = .{ .bg = th.card, .bg_hot = th.row_hover, .bg_sel = th.focus },
    };
    // 视口：固定宽 + clips，表比它宽时靠底部横条滚动
    const view_w = 656 * s;
    const tview = try sc.box(page, .{
        .axis = .row,
        .width = view_w,
        .height = tbl.height(s),
    }, .{ 0, 0, 0, 0 }, 0);
    tview.clips = true;
    tview.scroll_x = self.tbl_scroll;
    self.tbl_pending = try tbl.draw(sc, tview, api, s);
    self.tbl_view_w = view_w;
    self.tbl_content_w = tbl.width(s);

    _ = try sc.label(page, .{ .height = 20 * s }, "（列宽/排序只存在这一次运行里，没有落盘；表比视口宽时用底部横条滚）", 10.5 * s, th.ink_faint, 400, false);

    // 底部横条：内容宽 = 各列宽之和，视口宽 = 上面那个裁剪框的宽
    const hrow = try sc.box(page, .{ .axis = .row, .height = 10 * s }, .{ 0, 0, 0, 0 }, 0);
    const hbar_v = widgets.scrollbar.Bar{
        .track_h = view_w,
        .view = view_w,
        .content = tbl.width(s),
        .offset = self.tbl_scroll,
        .axis = .horizontal,
        .style = .{
            .track_w = 10,
            .thumb_w = 10,
            .radius = 5,
            .min_len = 24,
            .flush = true,
            .track = elevate(th.card, 0.04),
            .thumb = elevate(th.ink_faint, 0.10),
            .hover = elevate(th.ink_dim, 0.10),
            .active = elevate(th.ink_dim, 0.20),
        },
    };
    if (try widgets.scrollbar.draw(sc, hrow, hbar_v, s, .{
        .dragging = self.tbl_h_drag,
        .hovered = if (self.cur_hover) |h| h == view_ids.tbl_h_thumb else false,
    }, .{ .track = view_ids.tbl_h_track, .thumb = view_ids.tbl_h_thumb })) |d| {
        self.tbl_h_pending = d.rail;
    } else {
        self.tbl_h_pending = null;
        self.tbl_h_track = .{ 0, 0, 0, 0 };
    }
}

/// 横条的几何（和画出来那根同参数；只算不画）。
fn hbar(self: *const Demo) widgets.scrollbar.Bar {
    return .{
        .track_h = self.tbl_view_w,
        .view = self.tbl_view_w,
        .content = self.tbl_content_w,
        .axis = .horizontal,
        .style = .{
            .track_w = 10,
            .thumb_w = 10,
            .radius = 5,
            .min_len = 24,
            .flush = true,
        },
    };
}

/// 把鼠标 x 换成横向滚动量（`tbl_h_grab` 是按下时相对滑块的偏移）。
fn scrollH(self: *Demo, api: *app.App.ViewApi, x: f32) void {
    if (self.tbl_h_track[2] <= 0) return;
    const bar = hbar(self);
    self.tbl_scroll = bar.offsetAt(api.scale, x - self.tbl_h_track[0] - self.tbl_h_grab);
    // 横向滚动 = 整片内容换位，脏区不够用
    api.markFullRedraw();
    api.requestFrame();
}

/// 表格最后一列的格内控件。`Table.cell_fn` 只给 `ctx` 不给 `ViewApi`，
/// 所以 hover 状态走 `Demo.cur_hover`（建树前刚读过）。
fn tableCellThunk(
    ctx: ?*anyopaque,
    sc: *scene.Scene,
    parent: *scene.Node,
    row_i: usize,
    col_i: usize,
    inner_w: f32,
    s: f32,
) anyerror!bool {
    _ = inner_w;
    const self: *Demo = @ptrCast(@alignCast(ctx orelse return false));
    if (col_i != 3 or row_i >= self.tbl_checks.len) return false;
    const id = view_ids.tbl_check_base + @as(u32, @intCast(row_i));
    const hot = if (self.cur_hover) |h| h == id else false;
    _ = try (widgets.Checkbox{
        .id = id,
        .state = if (self.tbl_checks[row_i]) .on else .off,
        // 读屏念"复选框 <文件名>"，视觉上一个字都不多画
        .a11y_name = if (row_i < self.tbl_names.len) self.tbl_names[row_i] else null,
    }).drawWith(sc, parent, hot, s);
    return true;
}
