//! 单选（Radio）：一个圆点 + 一段文案，`value == selected` 即选中。
//!
//! 规格照 MyGo `ui/coreRadio` 搬：
//! - 外圈直径 `Space(4)` = 16，圆角取一半 = 圆
//! - 选中：强调色实心 + 内白点直径 `Space(1.5)` = 6（居中）
//! - 未选中：透明底 + 1px 描边；悬停时描边转强调色（MyGo 的 `styleFn` 行为）
//!
//! 组语义（互斥）不在这里做：调用方拿 `value` 去比 `*selected`，选就写回，
//! 和 MyGo 的 `radioValue[T]{selected, value}` 是一个意思。

const std = @import("std");
const scene = @import("../scene/scene.zig");
const layout = @import("../layout/layout.zig");

const Node = scene.Node;

pub const Style = struct {
    size: f32 = 16,
    edge: [4]f32 = .{ 0.40, 0.40, 0.44, 1 },
    edge_hot: [4]f32 = .{ 0.35, 0.62, 1.0, 1 },
    fill: [4]f32 = .{ 0.35, 0.62, 1.0, 1 },
    dot: [4]f32 = .{ 1, 1, 1, 1 },
    /// 内白点直径（MyGo `Space(1.5)`）
    dot_d: f32 = 6,
    label: [4]f32 = .{ 0.92, 0.92, 0.94, 1 },
    gap: f32 = 8,
    font_size: f32 = 13,
    weight: u16 = 400,
    dim: f32 = 0.45,
};

pub const Look = struct {
    size: f32,
    bg: [4]f32,
    edge: [4]f32,
    edge_w: f32,
    dot: [4]f32,
    dot_d: f32,
    gap: f32,
    font_size: f32,
    weight: u16,
    label: [4]f32,
    clickable: bool,
};

pub const Radio = struct {
    id: u32,
    label: ?[]const u8 = null,
    on: bool = false,
    disabled: bool = false,
    style: Style = .{},

    pub fn resolve(self: Radio, hot: bool, s: f32) Look {
        const st = self.style;
        const size = st.size * s;
        const gap = st.gap * s;
        if (self.disabled) {
            return .{
                .size = size,
                .bg = if (self.on) dim(st.fill, st.dim) else .{ 0, 0, 0, 0 },
                .edge = dim(st.edge, st.dim),
                .edge_w = if (self.on) 0 else 1 * s,
                .dot = dim(st.dot, st.dim),
                .dot_d = st.dot_d * s,
                .gap = gap,
                .font_size = st.font_size * s,
                .weight = st.weight,
                .label = dim(st.label, st.dim),
                .clickable = false,
            };
        }
        return .{
            .size = size,
            .bg = if (self.on) st.fill else .{ 0, 0, 0, 0 },
            // 未选中悬停：描边转强调色（MyGo 的 dot.styleFn）
            .edge = if (!self.on and hot) st.edge_hot else st.edge,
            .edge_w = if (self.on) 0 else 1 * s,
            .dot = st.dot,
            .dot_d = st.dot_d * s,
            .gap = gap,
            .font_size = st.font_size * s,
            .weight = st.weight,
            .label = st.label,
            .clickable = true,
        };
    }

    pub fn draw(self: Radio, sc: *scene.Scene, parent: ?*Node, api: anytype, s: f32) !*Node {
        const hot = if (api.hover()) |h| h == self.id else false;
        return self.drawWith(sc, parent, hot, s);
    }

    pub fn drawWith(self: Radio, sc: *scene.Scene, parent: ?*Node, hot: bool, s: f32) !*Node {
        const lk = self.resolve(hot, s);
        // 行宽贴内容（环按节点矩形画，撑满会把环拉成整行宽）
        var row_w: f32 = lk.size;
        if (self.label) |txt| row_w = lk.size + lk.gap + sc.text.measure(txt, lk.font_size, lk.weight);
        const row = try sc.box(parent, .{
            .axis = .row,
            .width = row_w,
            .gap = lk.gap,
            .cross_align = .center,
        }, .{ 0, 0, 0, 0 }, 0);
        if (lk.clickable) row.hit_id = self.id;
        row.tabbable = true;

        const ring = try sc.box(row, .{
            .axis = .row,
            .width = lk.size,
            .height = lk.size,
            .main_align = .center,
            .cross_align = .center,
        }, lk.bg, lk.size / 2);
        if (lk.edge_w > 0) _ = ring.outline(lk.edge_w, lk.edge);
        if (self.on) {
            const d = @max(2, lk.dot_d);
            _ = try sc.box(ring, .{ .width = d, .height = d }, lk.dot, d / 2);
        }

        if (self.label) |txt| {
            _ = try sc.label(row, .{}, txt, lk.font_size, lk.label, lk.weight, false);
        }
        return row;
    }
};

fn dim(c: [4]f32, k: f32) [4]f32 {
    return .{ c[0] * k, c[1] * k, c[2] * k, c[3] * k };
}

test "radio.resolve：选中实心无描边，未选中悬停描边转强调色" {
    const r = Radio{ .id = 2, .on = true };
    const on = r.resolve(false, 1.0);
    try std.testing.expectEqual(r.style.fill, on.bg);
    try std.testing.expectEqual(@as(f32, 0), on.edge_w);

    const off = (Radio{ .id = 2 }).resolve(false, 1.0);
    try std.testing.expectEqual(@as(f32, 0), off.bg[3]);
    try std.testing.expectEqual(r.style.edge, off.edge);

    const hot = (Radio{ .id = 2 }).resolve(true, 1.0);
    try std.testing.expectEqual(r.style.edge_hot, hot.edge);
    // 已选中的悬停不再改描边（没有描边）
    try std.testing.expectEqual(@as(f32, 0), r.resolve(true, 1.0).edge_w);

    const d = (Radio{ .id = 2, .disabled = true }).resolve(true, 1.0);
    try std.testing.expect(!d.clickable);
}

test "radio.resolve：圆与外圈按缩放走" {
    const lk = (Radio{ .id = 2, .on = true }).resolve(false, 2.0);
    try std.testing.expectEqual(@as(f32, 32), lk.size);
    try std.testing.expectEqual(@as(f32, 12), lk.dot_d);
}

test "radio.draw 能被引用" {
    _ = Radio.draw;
    _ = Radio.drawWith;
}
