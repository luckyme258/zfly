//! 悬停提示（Tooltip）：贴着锚点的一小块浮层，一行字。
//!
//! 这是从 demo 的 `buildOverlays` 里抽出来的——原来那段是 `App.popup()` 手搓的：
//! 「右侧优先、越界翻左、垂直居中、夹在屏内」，四个判断都写在建树代码里，没法单测。
//! 现在拆成 `place()`（纯几何）+ `draw()`（建 `layer` + 一行 label）。
//!
//! 和 demo 那版的**唯一外观差异**：不画软阴影。阴影贴图是 App 的资源
//! （`self.shadow` 的 uv），控件不该持有；要看阴影就用调用方自己的 `popup`。

const std = @import("std");
const scene = @import("../scene/scene.zig");
const layout = @import("../layout/layout.zig");

const Node = scene.Node;

pub const Rect = struct { x: f32, y: f32, w: f32, h: f32 };

pub const Style = struct {
    bg: [4]f32 = .{ 0.16, 0.17, 0.20, 1 },
    fg: [4]f32 = .{ 0.92, 0.93, 0.95, 1 },
    edge: ?[4]f32 = .{ 0.22, 0.25, 0.32, 1 },
    edge_w: f32 = 1,
    radius: f32 = 8,
    pad_x: f32 = 11,
    pad_y: f32 = 6,
    font_size: f32 = 12,
    weight: u16 = 400,
    /// 与锚点的水平间距 / 距屏幕边缘的安全距
    gap: f32 = 10,
    margin: f32 = 8,
};

/// 纯几何：由锚点矩形 + 提示框尺寸算出落点。
/// 右侧优先；右边放不下就翻到左边；两边都不够就夹在屏内。
pub fn place(
    ax: f32,
    ay: f32,
    aw: f32,
    ah: f32,
    tip_w: f32,
    tip_h: f32,
    screen_w: f32,
    screen_h: f32,
    st: Style,
    s: f32,
) Rect {
    const gap = st.gap * s;
    const mg = st.margin * s;
    var x = ax + aw + gap;
    if (x + tip_w > screen_w - mg) x = ax - gap - tip_w;
    x = @max(mg, @min(x, @max(mg, screen_w - mg - tip_w)));
    // 垂直方向：与锚点居中对齐，再夹进屏内
    const y = std.math.clamp(ay + (ah - tip_h) * 0.5, mg, @max(mg, screen_h - mg - tip_h));
    return .{ .x = x, .y = y, .w = tip_w, .h = tip_h };
}

pub const Tooltip = struct {
    text: []const u8,
    style: Style = .{},

    /// 量这个提示框要多大（调用方先用它算 place，再传进 draw）
    pub fn measure(self: Tooltip, sc: *scene.Scene, s: f32) [2]f32 {
        const st = self.style;
        const tw = sc.text.measure(self.text, st.font_size * s, st.weight);
        const lh: f32 = @floatFromInt(sc.text.lineHeightI(st.weight, st.font_size * s));
        return .{ tw + st.pad_x * 2 * s, lh + st.pad_y * 2 * s };
    }

    pub fn drawAt(self: Tooltip, sc: *scene.Scene, s: f32, r: Rect) !*Node {
        const st = self.style;
        const outer = try sc.layer(r.x, r.y, r.w, r.h, st.edge orelse st.bg, st.radius * s);
        outer.box.style.pad = .{ st.edge_w * s, st.edge_w * s, st.edge_w * s, st.edge_w * s };
        outer.box.style.gap = 0;
        const inner = try sc.box(outer, .{
            .axis = .row,
            .width = r.w - 2 * st.edge_w * s,
            .height = r.h - 2 * st.edge_w * s,
            .pad = .{ st.pad_x * s, 0, st.pad_x * s, 0 },
            .cross_align = .center,
        }, st.bg, @max(0, st.radius * s - st.edge_w * s));
        _ = try sc.label(inner, .{}, self.text, st.font_size * s, st.fg, st.weight, false);
        return outer;
    }
};

test "tooltip.place：右侧优先，越界翻左，上下夹紧" {
    const st = Style{ .gap = 10, .margin = 8 };
    // 锚点在 (100,100) 96×24，提示 120×30：右侧 x=206 放得下 800 宽
    const right = place(100, 100, 96, 24, 120, 30, 800, 600, st, 1.0);
    try std.testing.expectEqual(@as(f32, 206), right.x);
    try std.testing.expectEqual(@as(f32, 97), right.y); // 100 + (24-30)/2 = 97

    // 锚点靠右（x=700），右侧 806+120 越界 → 翻到左边 700-10-120=570
    const left = place(700, 100, 96, 24, 120, 30, 800, 600, st, 1.0);
    try std.testing.expectEqual(@as(f32, 570), left.x);

    // 锚点贴顶：垂直居中被夹到 margin
    const top = place(100, 2, 96, 10, 120, 30, 800, 600, st, 1.0);
    try std.testing.expectEqual(@as(f32, 8), top.y);

    // 缩放只作用在 gap / margin 上
    const sc2 = place(100, 100, 96, 24, 120, 30, 800, 600, st, 2.0);
    try std.testing.expectEqual(@as(f32, 100 + 96 + 20), sc2.x);
}

test "tooltip.measure 与 drawAt 能被引用（编译期过一遍函数体）" {
    _ = Tooltip.measure;
    _ = Tooltip.drawAt;
    _ = place;
}
