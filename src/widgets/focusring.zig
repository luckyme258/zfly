//! 焦点环（FocusRing）：键盘焦点落在哪个控件上，就在它外面套一圈描边。
//!
//! 规格照 MyGo `paint.go:ring` / `theme.go` 搬：
//! - 环的**内边**在控件盒外侧 `offset` = 1，线宽 `width` = 2
//! - 颜色：亮色 `RGBA(37,99,235,0.55)`、暗色 `RGBA(96,165,250,0.6)`
//! - 圆角跟随控件圆角 + (offset + width)，跟 CSS 的 outline 一样
//! - **outline 语义**：外扩出去画，不占布局、不推挤邻居、不改尺寸
//!
//! 什么时候画由调用方决定，规则照抄 MyGo：`focused and focus_visible`——
//! 键盘（Tab/方向键）把焦点移过来才画，鼠标点出来的焦点**不画**。
//! 这个判定在 App 侧，`focus_visible` 是全窗口一个标志（鼠标按下置 false，
//! 键盘导航置 true），不是每个控件各自记。
//!
//! 用法（在框已经 solve 完之后）：
//! ```zig
//! if (focusring.outer(0, rect, 1, 1)) |r| try focusring.drawAt(sc, r, radius, .{}, s);
//! ```

const std = @import("std");
const scene = @import("../scene/scene.zig");

pub const Style = struct {
    /// 环内边距控件盒的距离
    offset: f32 = 1,
    /// 环的线宽
    width: f32 = 2,
    /// 默认取亮色的半透明蓝；暗色主题由调用方传 Style 覆盖
    color: [4]f32 = .{ 37.0 / 255.0, 99.0 / 255.0, 235.0 / 255.0, 0.55 },
};

/// 暗色主题的环色（MyGo 暗色是 RGBA(96,165,250,0.6)）
pub const dark_color: [4]f32 = .{ 96.0 / 255.0, 165.0 / 255.0, 250.0 / 255.0, 0.6 };

pub const Rect = struct { x: f32, y: f32, w: f32, h: f32 };

/// 环的外接矩形：控件盒四边各外扩 `offset + width`。
pub fn outer(x: f32, y: f32, w: f32, h: f32, off: f32, wid: f32) Rect {
    const d = off + wid;
    return .{ .x = x - d, .y = y - d, .w = w + 2 * d, .h = h + 2 * d };
}

/// 环的圆角：控件圆角同比例外扩（负圆角先夹到 0）。
pub fn radius(inner: f32, off: f32, wid: f32) f32 {
    return @max(0, inner) + off + wid;
}

/// 把环画出来。必须已经知道控件矩形（即布局求解之后）。
pub fn drawAt(sc: *scene.Scene, r: Rect, inner_radius: f32, st: Style, s: f32) !*scene.Node {
    const wid = st.width * s;
    const node = try sc.layer(r.x, r.y, r.w, r.h, .{ 0, 0, 0, 0 }, radius(inner_radius, st.offset * s, wid));
    return node.outline(wid, st.color);
}

test "focusring.outer：四边各外扩 offset+width" {
    const r = outer(100, 50, 200, 40, 1, 2);
    try std.testing.expectEqual(@as(f32, 97), r.x);
    try std.testing.expectEqual(@as(f32, 47), r.y);
    try std.testing.expectEqual(@as(f32, 206), r.w); // 200 + 2*3
    try std.testing.expectEqual(@as(f32, 46), r.h);
}

test "focusring.radius：圆角跟着外扩，但不小于 0" {
    try std.testing.expectEqual(@as(f32, 11), radius(8, 1, 2));
    try std.testing.expectEqual(@as(f32, 3), radius(0, 1, 2));
    try std.testing.expectEqual(@as(f32, 3), radius(-10, 1, 2)); // 负圆角夹到 0，再加外扩量
}

test "focusring.outer：零尺寸控件也能算出环（不是 0 面积）" {
    const r = outer(0, 0, 0, 0, 1, 2);
    try std.testing.expectEqual(@as(f32, 6), r.w);
    try std.testing.expectEqual(@as(f32, 6), r.h);
}
