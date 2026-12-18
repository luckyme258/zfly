//! 可点行（Row）：一行「左边一条强调条 + 主文案 + 副文案」，hover 变色、选中点亮。
//!
//! 这是侧栏、选集、搜索结果共用的那个形状，所以抽出来。
//! 纯函数口径：选中/悬停都由调用方给（`selected` / `api.hover()`），点击走 `click(id)`。

const std = @import("std");
const scene = @import("../scene/scene.zig");
const layout = @import("../layout/layout.zig");

const Node = scene.Node;

pub const Style = struct {
    bg: [4]f32 = .{ 0, 0, 0, 0 },
    bg_hot: [4]f32 = .{ 0.18, 0.18, 0.21, 1 },
    bg_on: [4]f32 = .{ 0.22, 0.22, 0.26, 1 },
    fg: [4]f32 = .{ 0.85, 0.85, 0.88, 1 },
    fg_on: [4]f32 = .{ 1, 1, 1, 1 },
    sub: [4]f32 = .{ 0.55, 0.55, 0.6, 1 },
    /// 选中时左边那条竖条
    accent: [4]f32 = .{ 0.35, 0.62, 1, 1 },
    accent_w: f32 = 3,
    radius: f32 = 7,
    pad_x: f32 = 12,
    pad_y: f32 = 8,
    gap: f32 = 6,
    font_size: f32 = 13,
    weight: u16 = 400,
    font_size_sub: f32 = 11,
    dim: f32 = 0.45,
};

pub const Look = struct {
    bg: [4]f32,
    fg: [4]f32,
    sub: [4]f32,
    accent: [4]f32,
    accent_w: f32,
    radius: f32,
    pad_x: f32,
    pad_y: f32,
    gap: f32,
    font_size: f32,
    weight: u16,
    font_size_sub: f32,
    clickable: bool,
    show_accent: bool,
};

pub const Row = struct {
    id: u32,
    label: []const u8,
    /// 第二行小字（null = 单行）
    sub: ?[]const u8 = null,
    selected: bool = false,
    disabled: bool = false,
    style: Style = .{},
    /// >0 时吃掉父容器剩余空间（做「竖排列表里每行等高」用）
    grow: f32 = 0,

    pub fn resolve(self: Row, hot: bool, s: f32) Look {
        const st = self.style;
        const base = Look{
            .bg = st.bg,
            .fg = st.fg,
            .sub = st.sub,
            .accent = st.accent,
            .accent_w = st.accent_w * s,
            .radius = st.radius * s,
            .pad_x = st.pad_x * s,
            .pad_y = st.pad_y * s,
            .gap = st.gap * s,
            .font_size = st.font_size * s,
            .weight = st.weight,
            .font_size_sub = st.font_size_sub * s,
            .clickable = true,
            .show_accent = self.selected,
        };
        if (self.disabled) {
            var l = base;
            l.bg = dim(st.bg, st.dim);
            l.fg = dim(st.fg, st.dim);
            l.sub = dim(st.sub, st.dim);
            l.accent = dim(st.accent, st.dim);
            l.clickable = false;
            return l;
        }
        var l = base;
        if (self.selected) {
            l.bg = st.bg_on;
            l.fg = st.fg_on;
        } else if (hot) {
            l.bg = st.bg_hot;
        }
        return l;
    }

    pub fn draw(self: Row, sc: *scene.Scene, parent: ?*Node, api: anytype, s: f32) !*Node {
        const hot = if (api.hover()) |h| h == self.id else false;
        return self.drawWith(sc, parent, hot, s);
    }

    pub fn drawWith(self: Row, sc: *scene.Scene, parent: ?*Node, hot: bool, s: f32) !*Node {
        const lk = self.resolve(hot, s);
        const row = try sc.box(parent, .{
            .axis = .row,
            .radius = 0,
            .pad = .{ lk.pad_x, lk.pad_y, lk.pad_x, lk.pad_y },
            .gap = lk.gap,
            .cross_align = .center,
            .grow = self.grow,
        }, lk.bg, lk.radius);
        if (lk.clickable) row.hit_id = self.id;
        if (lk.show_accent) {
            _ = try sc.box(row, .{
                .width = lk.accent_w,
                .height = lk.pad_y * 3,
            }, lk.accent, lk.accent_w / 2);
        }
        const col = try sc.box(row, .{
            .axis = .column,
            .gap = 2 * s,
            .cross_align = .start,
            .grow = 1,
        }, .{ 0, 0, 0, 0 }, 0);
        _ = try sc.label(col, .{}, self.label, lk.font_size, lk.fg, lk.weight, false);
        if (self.sub) |sub| {
            _ = try sc.label(col, .{}, sub, lk.font_size_sub, lk.sub, 400, false);
        }
        return row;
    }
};

fn dim(c: [4]f32, k: f32) [4]f32 {
    return .{ c[0] * k, c[1] * k, c[2] * k, c[3] * k };
}

test "row.resolve：选中优先于 hover，禁用不可点且变暗" {
    const r = Row{ .id = 9, .label = "x" };
    const plain = r.resolve(false, 1.0);
    try std.testing.expectEqual(r.style.bg, plain.bg);
    try std.testing.expect(!plain.show_accent);
    try std.testing.expect(plain.clickable);

    const hot = r.resolve(true, 1.0);
    try std.testing.expectEqual(r.style.bg_hot, hot.bg);

    const sel = (Row{ .id = 9, .label = "x", .selected = true }).resolve(true, 1.0);
    try std.testing.expectEqual(r.style.bg_on, sel.bg);
    try std.testing.expect(sel.show_accent);
    try std.testing.expectEqual(r.style.fg_on, sel.fg);

    const off = (Row{ .id = 9, .label = "x", .disabled = true, .selected = true }).resolve(false, 1.0);
    try std.testing.expect(!off.clickable);
    try std.testing.expect(off.fg[0] < r.style.fg[0]);
    try std.testing.expectEqual(r.style.pad_x * 2.0, r.resolve(false, 2.0).pad_x);
}

test "row.draw 能被引用（编译期过一遍函数体）" {
    _ = Row.draw;
    _ = Row.drawWith;
}
