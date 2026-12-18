//! 轻提示（Toast）：居底、一条圆角胶囊，自己算位置（用 `Scene.layer` 绝对定位）。
//!
//! 不做「几秒后自动消失」——那是状态，归调用方：把 `text` 存起来、`setTimer` 到点清空。
//! 控件只负责「文字 → 一个摆好的胶囊」。

const std = @import("std");
const scene = @import("../scene/scene.zig");
const layout = @import("../layout/layout.zig");

const Node = scene.Node;

pub const Style = struct {
    bg: [4]f32 = .{ 0.16, 0.16, 0.18, 0.96 },
    fg: [4]f32 = .{ 0.95, 0.95, 0.97, 1 },
    edge: ?[4]f32 = .{ 1, 1, 1, 0.08 },
    radius: f32 = 10,
    pad_x: f32 = 16,
    pad_y: f32 = 9,
    /// 距客户区底边
    bottom: f32 = 56,
    font_size: f32 = 13,
    weight: u16 = 400,
    /// 最宽占客户区宽度的比例（文字太长就按这个夹）
    max_w_ratio: f32 = 0.8,
};

pub const Rect = struct { x: f32, y: f32, w: f32, h: f32 };

/// 纯几何：胶囊摆在哪、多大。抽出来能单测（不碰 Scene）。
pub fn place(screen_w: f32, screen_h: f32, text_w: f32, line_h: f32, st: Style, s: f32) Rect {
    const pad_x = st.pad_x * s;
    const pad_y = st.pad_y * s;
    const widest = screen_w * st.max_w_ratio;
    const w = @min(widest, @max(text_w, 1) + pad_x * 2);
    const h = line_h + pad_y * 2;
    const x = @max(0, (screen_w - w) * 0.5);
    const y = @max(0, screen_h - st.bottom * s - h);
    return .{ .x = x, .y = y, .w = w, .h = h };
}

pub const Toast = struct {
    text: []const u8,
    style: Style = .{},

    /// 建在最上层（`sc.layer` 绝对定位，加入顺序即 z 序）。
    /// 调用方一般在「浮层前」那个钩子里画，保证压在所有普通节点上面。
    pub fn draw(self: Toast, sc: *scene.Scene, api: anytype, s: f32) !*Node {
        const st = self.style;
        const size = api.size();
        const text_w = sc.text.measure(self.text, st.font_size * s, st.weight);
        const line_h = @as(f32, @floatFromInt(sc.text.lineHeightI(st.weight, st.font_size * s)));
        const r = place(@floatFromInt(size[0]), @floatFromInt(size[1]), text_w, line_h, st, s);
        const n = try sc.layer(r.x, r.y, r.w, r.h, st.bg, st.radius * s);
        n.box.style.axis = .row;
        n.box.style.pad = .{ st.pad_x * s, st.pad_y * s, st.pad_x * s, st.pad_y * s };
        n.box.style.main_align = .center;
        n.box.style.cross_align = .center;
        if (st.edge) |e| _ = n.outline(1 * s, e);
        _ = try sc.label(n, .{}, self.text, st.font_size * s, st.fg, st.weight, false);
        return n;
    }
};

test "toast.place：居中、贴底、超长按比例夹宽" {
    const st = Style{};
    const r = place(1000, 700, 200, 18, st, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 500), r.x + r.w * 0.5, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 700 - st.bottom - r.h), r.y, 0.01);

    const wide = place(1000, 700, 5000, 18, st, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 800), wide.w, 0.01);

    // DPI 1.5：间距与字号一起放大，位置仍居中
    const r2 = place(1500, 1050, 300, 27, st, 1.5);
    try std.testing.expectApproxEqAbs(@as(f32, 750), r2.x + r2.w * 0.5, 0.01);
}

test "toast.draw 能被引用（编译期过一遍函数体）" {
    _ = Toast.draw;
}
