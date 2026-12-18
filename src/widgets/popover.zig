//! 锚点浮层（Popover）：挂在某个控件旁边的一块面板，内容随便填。
//!
//! Menu 是"一列可选项"的特例；Popover 是通用那个：给锚点矩形 + 想要多大，
//! 它算好位置、铺好面板和带内边距的正文容器，剩下的孩子调用方自己往里塞。
//!
//! 摆放口径照 MyGo 的 popover：
//! - 默认**贴锚点下方**，下方放不下翻到上方；
//! - `side = .right/.left` 时贴侧面，侧面放不下就往另一侧翻；
//! - 翻不过去就贴屏边（宁可盖住锚点，也不出屏）；
//! - 横向/纵向最后都夹在屏内。
//!
//! 用法（必须在布局求解之后）：
//! ```zig
//! const r = popover.place(a.x, a.y, a.w, a.h, w, h, cw, ch, .auto, .{}, s);
//! const po = try popover.draw(sc, r, .{}, s);
//! _ = try sc.label(po.body, .{}, "随便什么内容", 13 * s, ink, 400, false);
//! sc.solveOverlayOne(po.panel, cw);
//! ```

const std = @import("std");
const scene = @import("../scene/scene.zig");
const layout = @import("../layout/layout.zig");

const Node = scene.Node;

pub const Side = enum { auto, down, up, right, left };

pub const Style = struct {
    pad: f32 = 12,
    radius: f32 = 10,
    gap: f32 = 8,
    /// 与锚点的距离
    margin: f32 = 6,
    bg: [4]f32 = .{ 0.16, 0.17, 0.20, 1 },
    edge: [4]f32 = .{ 0.25, 0.26, 0.30, 1 },
    edge_w: f32 = 1,
};

pub const Rect = struct { x: f32, y: f32, w: f32, h: f32 };

pub const Parts = struct { panel: *Node, body: *Node };

/// 算位置。`w/h` 是想要的大小（内容要多大自己先量好）。
pub fn place(
    ax: f32,
    ay: f32,
    aw: f32,
    ah: f32,
    w: f32,
    h: f32,
    sw: f32,
    sh: f32,
    side: Side,
    st: Style,
    s: f32,
) Rect {
    const m = st.margin * s;

    // 先按 side 定一个方向，放不下再翻
    var mode = side;
    if (mode == .auto) mode = .down;
    if (mode == .down and ay + ah + m + h > sh) mode = if (ay - m - h >= 0) .up else .down;
    if (mode == .up and ay - m - h < 0) mode = if (ay + ah + m + h <= sh) .down else .up;
    if (mode == .right and ax + aw + m + w > sw) mode = if (ax - m - w >= 0) .left else .right;
    if (mode == .left and ax - m - w < 0) mode = if (ax + aw + m + w <= sw) .right else .left;

    var x: f32 = ax;
    var y: f32 = ay + ah + m;
    switch (mode) {
        .down => y = ay + ah + m,
        .up => y = ay - m - h,
        .right, .left => {
            // 侧面时纵向居中对齐锚点
            y = ay + ah / 2 - h / 2;
            x = if (mode == .right) ax + aw + m else ax - m - w;
        },
        .auto => {},
    }

    // 都夹在屏内（宁可盖住锚点也不出屏）
    if (x + w > sw) x = sw - w;
    if (x < 0) x = 0;
    if (y + h > sh) y = sh - h;
    if (y < 0) y = 0;
    return .{ .x = x, .y = y, .w = w, .h = h };
}

/// 建面板 + 正文容器。正文容器是竖排、带内边距，往里塞孩子就行。
pub fn draw(sc: *scene.Scene, r: Rect, st: Style, s: f32) !Parts {
    const panel = try sc.layer(r.x, r.y, r.w, r.h, st.bg, st.radius * s);
    if (st.edge_w > 0) _ = panel.outline(st.edge_w * s, st.edge);
    const body = try sc.box(panel, .{
        .axis = .column,
        .gap = st.gap * s,
        .pad = .{ st.pad * s, st.pad * s, st.pad * s, st.pad * s },
        .width = r.w,
        .height = r.h,
    }, .{ 0, 0, 0, 0 }, 0);
    return .{ .panel = panel, .body = body };
}

test "popover.place：默认贴下方，下方不够翻上方" {
    const st = Style{};
    const a = place(100, 100, 40, 20, 200, 100, 1000, 700, .auto, st, 1.0);
    try std.testing.expectEqual(@as(f32, 126), a.y); // 100+20+6
    try std.testing.expectEqual(@as(f32, 100), a.x);

    const b = place(100, 500, 40, 20, 200, 200, 1000, 700, .auto, st, 1.0);
    try std.testing.expectEqual(@as(f32, 294), b.y); // 500-6-200
}

test "popover.place：上下都不够时贴着屏边，不出屏" {
    const st = Style{};
    const r = place(100, 300, 40, 20, 200, 600, 1000, 640, .auto, st, 1.0);
    try std.testing.expect(r.y >= 0);
    try std.testing.expect(r.y + r.h <= 640 + 0.01);
}

test "popover.place：右侧放不下翻到左侧，纵向居中锚点" {
    const st = Style{};
    const r = place(800, 100, 40, 20, 200, 100, 1000, 700, .right, st, 1.0);
    // 右侧 800+40+6+200 > 1000 → 翻到左：800-6-200 = 594
    try std.testing.expectEqual(@as(f32, 594), r.x);
    // 纵向居中：100 + 10 - 50 = 60
    try std.testing.expectEqual(@as(f32, 60), r.y);
}

test "popover.place：横向夹在屏内，负坐标夹到 0" {
    const st = Style{};
    try std.testing.expectEqual(@as(f32, 800), place(900, 10, 20, 20, 200, 100, 1000, 700, .auto, st, 1.0).x);
    try std.testing.expectEqual(@as(f32, 0), place(-90, 10, 20, 20, 200, 100, 1000, 700, .auto, st, 1.0).x);
}

test "popover.draw 能被引用" {
    _ = draw;
}
