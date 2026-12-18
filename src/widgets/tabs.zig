//! 标签栏（Tabs）：一排可点的页签，选中那个底下压一条强调色指示条。
//!
//! 语义照 MyGo 的 `menu.go` 页签与 `input.go` 的焦点组搬：
//! - 整条栏是**一个 Tab 停靠点**，左右方向键在页签之间移动（不是每个页签一个停靠点），
//!   这是 MyGo `FocusGroup(Horizontal|Vertical)` 的做法；
//! - 点一下即切换；键盘移动只移焦点，Enter/Space 才确认（这里由调用方决定，
//!   控件只负责画与报 id）。
//! - 指示条：选中页签的**下沿**一条 2px 强调色，宽度跟着文案走（不是整条栏）。
//!
//! 和别的控件一样：纯函数、不持状态。`active` 由调用方给，点击自己处理。

const std = @import("std");
const scene = @import("../scene/scene.zig");
const layout = @import("../layout/layout.zig");

const Node = scene.Node;

pub const Style = struct {
    height: f32 = 38,
    /// 页签之间的空隙
    gap: f32 = 6,
    /// 页签内左右留白
    pad_x: f32 = 10,
    /// 指示条粗细
    indicator: f32 = 2,
    /// 文案与指示条之间
    label_gap: f32 = 8,
    fg: [4]f32 = .{ 0.62, 0.64, 0.70, 1 },
    fg_hot: [4]f32 = .{ 0.90, 0.91, 0.94, 1 },
    fg_on: [4]f32 = .{ 0.96, 0.96, 0.98, 1 },
    accent: [4]f32 = .{ 0.35, 0.62, 1.0, 1 },
    /// 悬停底色（null = 不铺）
    bg_hot: ?[4]f32 = null,
    font_size: f32 = 13,
    weight: u16 = 500,
    weight_on: u16 = 600,
};

pub const Look = struct {
    height: f32,
    gap: f32,
    pad_x: f32,
    indicator: f32,
    label_gap: f32,
    font_size: f32,
    weight: u16,
    weight_on: u16,
    bg_hot: ?[4]f32,
    surface: [4]f32,
};

pub const Tabs = struct {
    /// 第一个页签的 id；第 i 个是 `id_base + i`
    id_base: u32,
    items: []const []const u8,
    active: usize = 0,
    style: Style = .{},

    pub fn resolve(self: Tabs, s: f32) Look {
        const st = self.style;
        return .{
            .height = st.height * s,
            .gap = st.gap * s,
            .pad_x = st.pad_x * s,
            .indicator = st.indicator * s,
            .label_gap = st.label_gap * s,
            .font_size = st.font_size * s,
            .weight = st.weight,
            .weight_on = st.weight_on,
            .bg_hot = st.bg_hot,
            .surface = .{ 0, 0, 0, 0 },
        };
    }

    /// 第 i 个页签的三色（fg / fg_hot / fg_on 里挑一个）。
    pub fn fgAt(self: Tabs, i: usize, hot: bool) [4]f32 {
        const st = self.style;
        if (i == self.active) return st.fg_on;
        return if (hot) st.fg_hot else st.fg;
    }

    pub fn draw(self: Tabs, sc: *scene.Scene, parent: ?*Node, api: anytype, s: f32) !*Node {
        const hov = api.hover();
        const lk = self.resolve(s);
        const bar = try sc.box(parent, .{
            .axis = .row,
            .height = lk.height,
            .gap = lk.gap,
            .cross_align = .stretch,
        }, lk.surface, 0);

        for (self.items, 0..) |txt, i| {
            const id = self.id_base + @as(u32, @intCast(i));
            const hot = if (hov) |h| h == id else false;
            const w = if (i == self.active) lk.weight_on else lk.weight;
            // 页签宽度**先量出来**再写死：布局在"列里套列"时算不出子宽（
            // 会得到 0，四个文案就叠在一起了），所以这里不留隐式宽度。
            const tw = measure(sc, api, txt, lk.font_size, w) + lk.pad_x * 2;
            const tab = try sc.box(bar, .{
                .axis = .column,
                .main_align = .end,
                .cross_align = .center,
                .gap = lk.label_gap,
                .width = tw,
            }, if (hot and lk.bg_hot != null) lk.bg_hot.? else .{ 0, 0, 0, 0 }, 0);
            tab.hit_id = id;

            _ = try sc.label(tab, .{}, txt, lk.font_size, self.fgAt(i, hot), w, false);

            // 指示条：选中才有，宽度 = 页签宽（含左右留白）
            if (i == self.active) {
                _ = try sc.box(tab, .{ .width = tw, .height = lk.indicator }, self.style.accent, lk.indicator / 2);
            }
        }
        return bar;
    }
};

/// 量一段文案的宽：有字形系统就真量，没有就按字符数估（只在极早期会走到）。
fn measure(sc: *scene.Scene, api: anytype, txt: []const u8, size: f32, weight: u16) f32 {
    _ = sc;
    if (api.text()) |t| {
        return t.measure(txt, size, weight);
    }
    const n: f32 = @floatFromInt(txt.len);
    return n * size * 0.62;
}

test "tabs.fgAt：选中优先于悬停，未选中悬停加深" {
    const t = Tabs{ .id_base = 1, .items = &.{ "a", "b" }, .active = 1 };
    try std.testing.expectEqual(t.style.fg_on, t.fgAt(1, false));
    // 选中态即使悬停也还是 fg_on
    try std.testing.expectEqual(t.style.fg_on, t.fgAt(1, true));
    try std.testing.expectEqual(t.style.fg, t.fgAt(0, false));
    try std.testing.expectEqual(t.style.fg_hot, t.fgAt(0, true));
}

test "tabs.resolve：缩放作用在尺寸上，字重不缩放" {
    const lk = (Tabs{ .id_base = 1, .items = &.{} }).resolve(2.0);
    try std.testing.expectEqual(@as(f32, 76), lk.height);
    try std.testing.expectEqual(@as(f32, 4), lk.indicator);
    try std.testing.expectEqual(@as(u16, 600), lk.weight_on);
}

test "tabs.draw 能被引用" {
    _ = Tabs.draw;
}
