//! 菜单（Menu）：一列可选项的浮层，支持分隔线、表头、右侧快捷键、勾选位、禁用态。
//!
//! 几何照 MyGo `menu.go` 与 zfly 自己顶栏菜单已在用的那套数字：
//! 宽 190、内边距 5、项高 34、项间距 2、圆角 8、项圆角 6。
//!
//! **只做"画 + 算"**，三件事留给调用方：
//! 1. 什么时候开、什么时候关（含点外关闭）；
//! 2. 键盘的 ↑/↓ 移动高亮（这里给 `move()`，但要跨菜单组/子菜单还是调用方的事）；
//! 3. 点了哪一项（`itemAt()` 把坐标换成下标，分隔线/表头/禁用项返回 null）。
//!
//! 位置由 `place()` 决定：**优先贴在锚点下方**，下方放不下就翻到上方，
//! 横向超屏就夹回来——和 MyGo 的 popover 摆放同一口径。

const std = @import("std");
const scene = @import("../scene/scene.zig");
const layout = @import("../layout/layout.zig");

const Node = scene.Node;

pub const Kind = enum {
    normal,
    /// 一条 1px 分隔线
    separator,
    /// 分组标题：小字、不可点
    header,
};

pub const Item = struct {
    label: []const u8,
    /// 右侧的快捷键提示（"Ctrl+C" 之类）
    shortcut: ?[]const u8 = null,
    kind: Kind = .normal,
    enabled: bool = true,
    /// 前面是否显示一个勾（"显示侧栏"这类开关项）
    checked: bool = false,
};

pub const Style = struct {
    width: f32 = 190,
    pad: f32 = 5,
    item_h: f32 = 34,
    /// 项与项之间的缝
    gap: f32 = 2,
    /// 分隔线占的高度（线在中间）
    sep_h: f32 = 9,
    item_pad_x: f32 = 10,
    radius: f32 = 8,
    item_radius: f32 = 6,
    bg: [4]f32 = .{ 0.16, 0.17, 0.20, 1 },
    edge: [4]f32 = .{ 0.24, 0.25, 0.29, 1 },
    fg: [4]f32 = .{ 0.90, 0.91, 0.94, 1 },
    fg_disabled: [4]f32 = .{ 0.45, 0.46, 0.50, 1 },
    shortcut_fg: [4]f32 = .{ 0.55, 0.56, 0.62, 1 },
    hot_bg: [4]f32 = .{ 0.24, 0.26, 0.31, 1 },
    check_fg: [4]f32 = .{ 0.35, 0.62, 1.0, 1 },
    font_size: f32 = 13,
    shortcut_size: f32 = 11.5,
    weight: u16 = 400,
    /// 勾位宽（勾 + 间距），只在有勾选项时占位
    check_w: f32 = 18,
    /// 与锚点的间距
    margin: f32 = 2,
};

pub const Rect = struct { x: f32, y: f32, w: f32, h: f32 };

/// 某一项占的高度。
pub fn itemHeight(it: Item, st: Style, s: f32) f32 {
    return switch (it.kind) {
        .separator => st.sep_h * s,
        else => st.item_h * s,
    };
}

/// 整个菜单的高度（含上下内边距；项之间只有 gap，末尾不加）。
pub fn height(items: []const Item, st: Style, s: f32) f32 {
    if (items.len == 0) return st.pad * 2 * s;
    var h: f32 = st.pad * 2 * s;
    for (items, 0..) |it, i| {
        h += itemHeight(it, st, s);
        if (i + 1 < items.len) h += st.gap * s;
    }
    return h;
}

/// 摆位置：锚点下方优先，放不下翻到上方，横向夹在屏内。
pub fn place(
    ax: f32,
    ay: f32,
    ah: f32,
    mw: f32,
    mh: f32,
    sw: f32,
    sh: f32,
    st: Style,
    s: f32,
) Rect {
    const m = st.margin * s;
    var y = ay + ah + m;
    if (y + mh > sh) {
        const up = ay - m - mh;
        // 上方也放不下：取空间大的一侧，仍放不下就贴边
        y = if (up >= 0) up else @max(0, sh - mh);
    }
    var x = ax;
    if (x + mw > sw) x = @max(0, sw - mw);
    if (x < 0) x = 0;
    return .{ .x = x, .y = y, .w = mw, .h = mh };
}

/// 坐标 → 项下标。分隔线/表头/禁用项返回 null（它们不能点）。
pub fn itemAt(items: []const Item, st: Style, s: f32, r: Rect, py: f32) ?usize {
    var y = r.y + st.pad * s;
    const gap = st.gap * s;
    for (items, 0..) |it, i| {
        const h = itemHeight(it, st, s);
        if (py >= y and py < y + h) {
            return switch (it.kind) {
                .separator, .header => null,
                .normal => if (it.enabled) i else null,
            };
        }
        y += h + gap;
    }
    return null;
}

pub const Dir = enum { up, down };

/// 键盘移动高亮：跳过分隔线/表头/禁用项；到头不环绕（返回原值）。
pub fn move(items: []const Item, active: ?usize, dir: Dir) ?usize {
    const start: isize = if (active) |a| @as(isize, @intCast(a)) else -1;
    const step: isize = if (dir == .down) 1 else -1;
    var i = start + step;
    while (i >= 0 and i < @as(isize, @intCast(items.len))) : (i += step) {
        const it = items[@intCast(i)];
        if (it.kind == .normal and it.enabled) return @intCast(i);
    }
    return active;
}

pub fn draw(
    sc: *scene.Scene,
    items: []const Item,
    id_base: u32,
    r: Rect,
    active: ?usize,
    st: Style,
    s: f32,
) !*Node {
    const panel = try sc.layer(r.x, r.y, r.w, r.h, st.bg, st.radius * s);
    _ = panel.outline(1 * s, st.edge);

    const col = try sc.box(panel, .{
        .axis = .column,
        .gap = st.gap * s,
        .pad = .{ st.pad * s, st.pad * s, st.pad * s, st.pad * s },
    }, .{ 0, 0, 0, 0 }, 0);

    for (items, 0..) |it, i| {
        switch (it.kind) {
            .separator => {
                const line = try sc.box(col, .{
                    .height = st.sep_h * s,
                    .cross_align = .center,
                }, .{ 0, 0, 0, 0 }, 0);
                _ = line;
                _ = try sc.box(col, .{ .height = 1 * s }, st.edge, 0);
            },
            .header => {
                _ = try sc.label(
                    col,
                    .{ .height = st.item_h * s },
                    it.label,
                    st.shortcut_size * s,
                    st.shortcut_fg,
                    600,
                    false,
                );
            },
            .normal => {
                const hot = if (active) |a| a == i else false;
                const row = try sc.box(col, .{
                    .axis = .row,
                    .height = st.item_h * s,
                    .pad = .{ st.item_pad_x * s, 0, st.item_pad_x * s, 0 },
                    .cross_align = .center,
                    .gap = 6 * s,
                }, if (hot and it.enabled) st.hot_bg else .{ 0, 0, 0, 0 }, st.item_radius * s);
                if (it.enabled) row.hit_id = id_base + @as(u32, @intCast(i));

                const fg = if (it.enabled) st.fg else st.fg_disabled;
                if (it.checked) {
                    _ = try sc.label(row, .{}, "✓", st.font_size * s, st.check_fg, 600, false);
                }
                _ = try sc.label(row, .{ .grow = 1 }, it.label, st.font_size * s, fg, st.weight, false);
                if (it.shortcut) |sc_txt| {
                    _ = try sc.label(row, .{}, sc_txt, st.shortcut_size * s, st.shortcut_fg, 400, false);
                }
            },
        }
    }
    return panel;
}

test "menu.height：含上下内边距与项间距，末尾不加 gap" {
    const st = Style{};
    const one = [_]Item{.{ .label = "a" }};
    try std.testing.expectEqual(@as(f32, 44), height(&one, st, 1.0)); // 5+34+5
    const two = [_]Item{ .{ .label = "a" }, .{ .label = "b" } };
    try std.testing.expectEqual(@as(f32, 80), height(&two, st, 1.0)); // 5+34+2+34+5
    const sep = [_]Item{ .{ .label = "a" }, .{ .label = "", .kind = .separator } };
    try std.testing.expectEqual(@as(f32, 55), height(&sep, st, 1.0)); // 5+34+2+9+5
}

test "menu.place：下方放不下翻到上方，两边都放不下就贴底" {
    const st = Style{};
    // 下方够：贴在锚点底下（margin 2）
    const a = place(100, 100, 30, 190, 200, 1000, 700, st, 1.0);
    try std.testing.expectEqual(@as(f32, 132), a.y);
    // 下方不够：翻到上面（400 - 2 - 200）
    const b = place(100, 400, 30, 190, 200, 1000, 600, st, 1.0);
    try std.testing.expectEqual(@as(f32, 198), b.y);
    // 上下都不够：贴底（不超出屏）
    const c = place(100, 300, 30, 190, 600, 1000, 620, st, 1.0);
    try std.testing.expectEqual(@as(f32, 20), c.y);
}

test "menu.place：横向超屏夹回来，负坐标夹到 0" {
    const st = Style{};
    try std.testing.expectEqual(@as(f32, 810), place(900, 10, 20, 190, 100, 1000, 700, st, 1.0).x);
    try std.testing.expectEqual(@as(f32, 0), place(-50, 10, 20, 190, 100, 1000, 700, st, 1.0).x);
}

test "menu.itemAt：分隔线与禁用项点不中" {
    const st = Style{};
    const items = [_]Item{
        .{ .label = "a" },
        .{ .label = "", .kind = .separator },
        .{ .label = "b", .enabled = false },
        .{ .label = "c" },
    };
    const r = Rect{ .x = 0, .y = 0, .w = 190, .h = height(&items, st, 1.0) };
    try std.testing.expectEqual(@as(?usize, 0), itemAt(&items, st, 1.0, r, 5 + 17));
    // 分隔线那一行
    try std.testing.expectEqual(@as(?usize, null), itemAt(&items, st, 1.0, r, 5 + 34 + 2 + 4));
    // 禁用项那一行
    try std.testing.expectEqual(@as(?usize, null), itemAt(&items, st, 1.0, r, 5 + 34 + 2 + 9 + 2 + 17));
    // 最后一项
    try std.testing.expectEqual(@as(?usize, 3), itemAt(&items, st, 1.0, r, 5 + 34 + 2 + 9 + 2 + 34 + 2 + 17));
}

test "menu.move：跳过不可选项，到头不环绕" {
    const items = [_]Item{
        .{ .label = "a" },
        .{ .label = "", .kind = .separator },
        .{ .label = "b" },
    };
    try std.testing.expectEqual(@as(?usize, 0), move(&items, null, .down));
    // 从 0 往下跳过分隔线到 2
    try std.testing.expectEqual(@as(?usize, 2), move(&items, 0, .down));
    // 到头保持不动
    try std.testing.expectEqual(@as(?usize, 2), move(&items, 2, .down));
    try std.testing.expectEqual(@as(?usize, 0), move(&items, 0, .up));
    // 往上从 2 跳过分隔线回到 0
    try std.testing.expectEqual(@as(?usize, 0), move(&items, 2, .up));
}

test "menu.draw 能被引用" {
    _ = draw;
}
