//! 下拉选择（Select）：一个「当前项 + 展开的下拉列表」。
//!
//! 拆成两半，因为两半的时机不同：
//! - `Field` 是常驻控件，在第一遍建树时画（`drawField`）；
//! - `List` 是浮层，得等 `solveRoot` 跑完、知道锚点真实矩形才建（`drawList`），
//!   所以 `List` 收的是**已经算好的矩形**，不是节点指针。
//!
//! 展开/收起、当前项、键盘上下都由调用方持有（控件不持状态、不吞事件）：
//! 点击字段 → `click(id)`，点选项 → `click(id_base + i)`。

const std = @import("std");
const scene = @import("../scene/scene.zig");
const layout = @import("../layout/layout.zig");

const Node = scene.Node;

pub const Rect = struct { x: f32, y: f32, w: f32, h: f32 };

pub const Style = struct {
    // ---- 字段（收起时那一条）----
    bg: [4]f32 = .{ 0.10, 0.11, 0.13, 1 },
    bg_hot: [4]f32 = .{ 0.15, 0.17, 0.20, 1 },
    fg: [4]f32 = .{ 0.90, 0.91, 0.93, 1 },
    fg_hot: [4]f32 = .{ 1, 1, 1, 1 },
    edge: ?[4]f32 = null,
    edge_w: f32 = 1,
    radius: f32 = 7,
    pad_x: f32 = 10,
    height: f32 = 28,
    font_size: f32 = 12,
    weight: u16 = 400,
    /// 右侧那个「⌄」（展开时转成「⌃」由调用方换字符，这里只管画）
    caret: ?[]const u8 = null,
    caret_gap: f32 = 6,
    dim: f32 = 0.45,

    // ---- 下拉列表 ----
    popup_bg: [4]f32 = .{ 0.11, 0.12, 0.15, 1 },
    popup_edge: ?[4]f32 = .{ 0.22, 0.24, 0.28, 1 },
    popup_radius: f32 = 7,
    popup_pad: f32 = 4,
    /// 字段与列表之间的缝（翻上去时也用它）
    gap: f32 = 4,
    item_pad_x: f32 = 8,
    item_h: f32 = 26,
    item_hot: [4]f32 = .{ 0.18, 0.21, 0.26, 1 },
    item_on: [4]f32 = .{ 0.16, 0.33, 0.55, 1 },
    item_fg: [4]f32 = .{ 0.86, 0.87, 0.90, 1 },
    item_fg_on: [4]f32 = .{ 1, 1, 1, 1 },
    /// 最多露几项（超了夹高，滚动留给调用方）
    max_items: u8 = 8,
};

/// 画「当前项」那一条。返回节点，`hit_id = id`。
pub const Field = struct {
    id: u32,
    label: []const u8,
    style: Style = .{},
    width: ?f32 = null,
    disabled: bool = false,
    /// 列表展开时字段保持高亮（和 Button 的 `drawWith(hot)` 同一个道理）
    open: bool = false,

    pub fn draw(self: Field, sc: *scene.Scene, parent: ?*Node, api: anytype, s: f32) !*Node {
        const hot = if (api.hover()) |h| h == self.id else false;
        return self.drawWith(sc, parent, hot, s);
    }

    pub fn drawWith(self: Field, sc: *scene.Scene, parent: ?*Node, hot_raw: bool, s: f32) !*Node {
        const st = self.style;
        const on = hot_raw or self.open;
        const k: f32 = if (self.disabled) st.dim else 1;
        const bg = if (on) st.bg_hot else st.bg;
        const fg0 = if (on) st.fg_hot else st.fg;
        const n = try sc.box(parent, .{
            .axis = .row,
            .width = if (self.width) |w| w * s else null,
            .height = st.height * s,
            .pad = .{ st.pad_x * s, 0, st.pad_x * s, 0 },
            .gap = st.caret_gap * s,
            .cross_align = .center,
        }, mul(bg, k), st.radius * s);
        if (!self.disabled) n.hit_id = self.id;
        if (st.edge) |e| _ = n.outline(st.edge_w * s, mul(e, k));
        _ = try sc.label(n, .{}, self.label, st.font_size * s, mul(fg0, k), st.weight, false);
        _ = try sc.spacer(n, 1);
        if (st.caret) |c| {
            _ = try sc.label(n, .{}, c, st.font_size * s, mul(fg0, k), st.weight, false);
        }
        return n;
    }
};

/// 纯几何：由锚点矩形 + 项数算出下拉列表矩形。优先向下，下方放不下就翻上去。
/// 传进来的都是像素（已乘 scale），所以能直接单测。
pub fn listPlace(
    anchor_x: f32,
    anchor_y: f32,
    anchor_w: f32,
    anchor_h: f32,
    count: usize,
    st: Style,
    s: f32,
    screen_w: f32,
    screen_h: f32,
) Rect {
    const rows: f32 = @floatFromInt(@min(count, @as(usize, st.max_items)));
    const h = rows * st.item_h * s + st.popup_pad * 2 * s;
    const gap = st.gap * s;
    const below = anchor_y + anchor_h + gap;
    const above = anchor_y - gap - h;
    // 下面装不下、上面装得下 → 翻上去；两边都装不下也留在下面（夹一下不越底）
    const y = if (below + h > screen_h and above >= 0) above else below;
    const x = anchor_x;
    const w = if (anchor_x + anchor_w > screen_w) @max(0, screen_w - anchor_x) else anchor_w;
    return .{ .x = x, .y = y, .w = w, .h = h };
}

/// 画下拉列表（浮层）。`r` 来自 `listPlace`。
pub const List = struct {
    id_base: u32,
    items: []const []const u8,
    /// 当前选中项（画成 `item_on`），越界当没有
    active: ?usize = null,
    style: Style = .{},

    pub fn draw(self: List, sc: *scene.Scene, api: anytype, s: f32, r: Rect) !void {
        const st = self.style;
        const hovered = api.hover();
        const panel = try sc.layer(r.x, r.y, r.w, r.h, st.popup_bg, st.popup_radius * s);
        panel.box.style.pad = .{ st.popup_pad * s, st.popup_pad * s, st.popup_pad * s, st.popup_pad * s };
        panel.box.style.gap = 0;
        panel.box.style.cross_align = .stretch;
        if (st.popup_edge) |e| _ = panel.outline(1 * s, e);
        const shown = @min(self.items.len, @as(usize, st.max_items));
        for (self.items[0..shown], 0..) |it, i| {
            const id = self.id_base + @as(u32, @intCast(i));
            const is_on = if (self.active) |a| a == i else false;
            const is_hot = if (hovered) |h| h == id else false;
            const bg = if (is_on) st.item_on else if (is_hot) st.item_hot else .{ 0, 0, 0, 0 };
            const row = try sc.box(panel, .{
                .axis = .row,
                .height = st.item_h * s,
                .pad = .{ st.item_pad_x * s, 0, st.item_pad_x * s, 0 },
                .cross_align = .center,
            }, bg, st.popup_radius * 0.5 * s);
            row.hit_id = id;
            _ = try sc.label(row, .{}, it, st.font_size * s, if (is_on) st.item_fg_on else st.item_fg, st.weight, false);
        }
    }
};

fn mul(c: [4]f32, k: f32) [4]f32 {
    return .{ c[0] * k, c[1] * k, c[2] * k, c[3] * k };
}

test "select.listPlace：向下优先，下方装不下翻上去" {
    const st = Style{};
    // 字段在 (100,100)、高 28；5 项 × 26 + 8 内边距 = 138；屏高 400 → 下面放得下
    const down = listPlace(100, 100, 160, 28, 5, st, 1.0, 800, 400);
    try std.testing.expectEqual(@as(f32, 132), down.y);
    try std.testing.expectEqual(@as(f32, 138), down.h);
    try std.testing.expectEqual(@as(f32, 100), down.x);

    // 字段在 y=330，屏高 400：下面只剩 70，装不下 138 → 翻到上面 330-4-138=188
    const up = listPlace(100, 330, 160, 28, 5, st, 1.0, 800, 400);
    try std.testing.expectEqual(@as(f32, 188), up.y);

    // 超过 max_items 时夹高（10 项只露 8 项）
    const many = listPlace(100, 100, 160, 28, 10, st, 1.0, 800, 600);
    try std.testing.expectEqual(@as(f32, 8 * 26 + 8), many.h);
}

test "select.draw 能被引用（编译期过一遍函数体）" {
    _ = Field.draw;
    _ = Field.drawWith;
    _ = List.draw;
}
