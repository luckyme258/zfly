//! 按钮：一个「圆角条 + 居中文案 + hover 变色」的复用件。
//!
//! 规矩（和框架一致）：**不认产品语义**。这里不认识 B 站、不认识主题字段名，
//! 颜色和尺寸全部由调用方从自己的主题里传进来；命中 id 也由调用方给。
//!
//! 用法：
//! ```zig
//! const b = widgets.Button{ .id = sid_login, .label = "登录", .style = .{
//!     .bg = th.btn, .bg_hot = th.btn_hot, .fg = th.ink,
//! } };
//! _ = try b.draw(sc, root, api, s);
//! ```
//! 点击照旧走 `ViewHook.on_event` 的 `click(sid_login)` —— 控件只负责画和给 hit_id，
//! 不吞事件、不维护状态（这是框架「视图是纯函数」的前提）。

const std = @import("std");
const scene = @import("../scene/scene.zig");
const layout = @import("../layout/layout.zig");

const Node = scene.Node;

/// 颜色 / 尺寸 / 字重。默认值是一套中性的深色底，够用但不绑定任何主题。
pub const Style = struct {
    bg: [4]f32 = .{ 0.16, 0.16, 0.18, 1 },
    bg_hot: [4]f32 = .{ 0.23, 0.23, 0.26, 1 },
    fg: [4]f32 = .{ 0.92, 0.92, 0.94, 1 },
    fg_hot: [4]f32 = .{ 1.0, 1.0, 1.0, 1.0 },
    /// 描边（null = 不画）。焦点的圈也用它。
    edge: ?[4]f32 = null,
    edge_w: f32 = 1,
    radius: f32 = 8,
    pad_x: f32 = 14,
    pad_y: f32 = 7,
    font_size: f32 = 13,
    weight: u16 = 500,
    /// 禁用态整体乘这个系数（0 = 全透明，1 = 不变）
    dim: f32 = 0.45,
};

/// 某一帧「实际该画成什么样」的结果。抽出来是为了能无窗口单测。
pub const Look = struct {
    bg: [4]f32,
    fg: [4]f32,
    edge: ?[4]f32,
    edge_w: f32,
    radius: f32,
    pad_x: f32,
    pad_y: f32,
    font_size: f32,
    weight: u16,
    clickable: bool,
};

pub const Button = struct {
    id: u32,
    label: []const u8,
    style: Style = .{},
    disabled: bool = false,
    /// 固定尺寸（null = 按文案撑开）
    width: ?f32 = null,
    height: ?f32 = null,
    /// >0 时参与父容器的剩余空间分配（做「占满一行」的按钮用）
    grow: f32 = 0,

    /// 把样式 + 交互态解析成这一帧的最终颜色/尺寸。纯函数，能单测。
    pub fn resolve(self: Button, hot: bool, s: f32) Look {
        const st = self.style;
        if (self.disabled) {
            return .{
                .bg = dim(st.bg, st.dim),
                .fg = dim(st.fg, st.dim),
                .edge = if (st.edge) |e| dim(e, st.dim) else null,
                .edge_w = st.edge_w,
                .radius = st.radius * s,
                .pad_x = st.pad_x * s,
                .pad_y = st.pad_y * s,
                .font_size = st.font_size * s,
                .weight = st.weight,
                .clickable = false,
            };
        }
        return .{
            .bg = if (hot) st.bg_hot else st.bg,
            .fg = if (hot) st.fg_hot else st.fg,
            .edge = st.edge,
            .edge_w = st.edge_w,
            .radius = st.radius * s,
            .pad_x = st.pad_x * s,
            .pad_y = st.pad_y * s,
            .font_size = st.font_size * s,
            .weight = st.weight,
            .clickable = true,
        };
    }

    /// 画进 `parent` 下，返回按钮那个节点（要再挂子节点或调 keyed 时用）。
    /// `api` 只用它的 `hover()`，鸭子类型，不 import app.zig（免得模块互相挂上）。
    pub fn draw(self: Button, sc: *scene.Scene, parent: ?*Node, api: anytype, s: f32) !*Node {
        const hot = if (api.hover()) |h| h == self.id else false;
        return self.drawWith(sc, parent, hot, s);
    }

    /// 同上，但交互态由调用方给：浮层展开时按钮要保持「亮」这类外部状态用它。
    pub fn drawWith(self: Button, sc: *scene.Scene, parent: ?*Node, hot: bool, s: f32) !*Node {
        const lk = self.resolve(hot, s);
        const style = layout.Style{
            .axis = .row,
            .width = if (self.width) |w| w * s else null,
            .height = if (self.height) |h| h * s else null,
            .pad = .{ lk.pad_x, lk.pad_y, lk.pad_x, lk.pad_y },
            .main_align = .center,
            .cross_align = .center,
            .grow = self.grow,
        };
        const n = try sc.box(parent, style, lk.bg, lk.radius);
        if (lk.clickable) n.hit_id = self.id;
        n.tabbable = true;
        // 无障碍语义：0x2B = ROLE_SYSTEM_PUSHBUTTON（读屏念"按钮"+按空格可激活）
        n.role = 0x0000002B;
        if (lk.edge) |e| _ = n.outline(lk.edge_w * s, e);
        _ = try sc.label(n, .{}, self.label, lk.font_size, lk.fg, lk.weight, false);
        return n;
    }
};

fn dim(c: [4]f32, k: f32) [4]f32 {
    return .{ c[0] * k, c[1] * k, c[2] * k, c[3] * k };
}

// ---- 测试：只测纯的部分（resolve），不碰 D3D / 真窗 ----

test "resolve：hover 用 hot 色，禁用态变暗且不可点" {
    const b = Button{ .id = 7, .label = "ok" };
    const normal = b.resolve(false, 2.0);
    try std.testing.expectEqual(b.style.bg, normal.bg);
    try std.testing.expect(normal.clickable);

    const hot = b.resolve(true, 2.0);
    try std.testing.expectEqual(b.style.bg_hot, hot.bg);
    try std.testing.expectEqual(b.style.fg_hot, hot.fg);

    const off = (Button{ .id = 7, .label = "ok", .disabled = true }).resolve(true, 2.0);
    try std.testing.expect(!off.clickable);
    try std.testing.expect(off.bg[0] < normal.bg[0]);
    // 缩放只作用在尺寸上，不作用在颜色上
    try std.testing.expectEqual(b.style.pad_x * 2.0, normal.pad_x);
    try std.testing.expectEqual(b.style.font_size * 2.0, normal.font_size);
}

test "resolve：edge 为 null 时不画描边，设了就跟着禁用变暗" {
    const plain = Button{ .id = 1, .label = "x" };
    try std.testing.expect(plain.resolve(false, 1.0).edge == null);

    const ringed = Button{ .id = 1, .label = "x", .style = .{ .edge = .{ 1, 1, 1, 1 } } };
    try std.testing.expectEqual([4]f32{ 1, 1, 1, 1 }, ringed.resolve(false, 1.0).edge.?);

    const off = (Button{ .id = 1, .label = "x", .disabled = true, .style = .{ .edge = .{ 1, 1, 1, 1 } } }).resolve(false, 1.0);
    try std.testing.expect(off.edge.?[0] < 1.0);
}
