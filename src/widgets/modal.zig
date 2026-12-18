//! 模态框（Modal）：整屏遮罩 + 居中面板 + 一行标题。
//!
//! 纯函数口径和其它控件一致：**不持状态、不吞事件**。
//! `id` 给遮罩（点遮罩 = 想关闭，由调用方 `click(id)` 判）；
//! `draw` 返回面板节点，内容由调用方往这个节点上挂——挂完再 `solveOverlays`，
//! 所以内容可以是任意布局，不需要在这里回调。
//!
//! 焦点陷阱/焦点恢复不是这里的事：控件不碰焦点链，调用方记住"开框前的 focus"即可。

const std = @import("std");
const scene = @import("../scene/scene.zig");
const layout = @import("../layout/layout.zig");

const Node = scene.Node;

pub const Rect = struct { x: f32, y: f32, w: f32, h: f32 };

pub const Style = struct {
    /// 遮罩（要能吃掉点击，所以默认不透明一半以上）
    scrim: [4]f32 = .{ 0, 0, 0, 0.55 },
    bg: [4]f32 = .{ 0.09, 0.10, 0.12, 1 },
    edge: ?[4]f32 = null,
    edge_w: f32 = 1,
    radius: f32 = 12,
    pad: f32 = 18,
    gap: f32 = 10,
    /// 面板最大占屏比：屏幕很小时靠它兜住，不至于伸出窗外
    max_w_ratio: f32 = 0.72,
    max_h_ratio: f32 = 0.80,
    title_size: f32 = 15,
    title_weight: u16 = 700,
    title: [4]f32 = .{ 0.92, 0.93, 0.95, 1 },
};

/// 纯几何：屏幕 + 期望尺寸 → 面板矩形（居中、按比例夹紧、对齐到整像素）。
/// 不接 `s`：调用方传进来的就是已经乘过 scale 的像素值，方便单测。
pub fn place(screen_w: f32, screen_h: f32, want_w: f32, want_h: f32, st: Style) Rect {
    const w = @min(want_w, @max(0, screen_w * st.max_w_ratio));
    const h = @min(want_h, @max(0, screen_h * st.max_h_ratio));
    return .{
        .x = @floor((screen_w - w) * 0.5),
        .y = @floor((screen_h - h) * 0.5),
        .w = w,
        .h = h,
    };
}

pub const Modal = struct {
    /// 遮罩的 hit_id（点遮罩关不关，由调用方决定）
    id: u32,
    title: ?[]const u8 = null,
    style: Style = .{},
    /// 期望尺寸（未乘 scale，draw 里乘）
    want_w: f32 = 380,
    want_h: f32 = 260,

    /// 画遮罩 + 面板 + 标题，返回面板节点；内容往返回的节点上挂。
    pub fn draw(self: Modal, sc: *scene.Scene, s: f32, screen_w: f32, screen_h: f32) !*Node {
        const st = self.style;
        const r = place(screen_w, screen_h, self.want_w * s, self.want_h * s, st);

        // 先遮罩（后建的在上层，所以面板一定压在遮罩之上）
        const scrim = try sc.layer(0, 0, screen_w, screen_h, st.scrim, 0);
        scrim.hit_id = self.id;

        const panel = try sc.layer(r.x, r.y, r.w, r.h, st.bg, st.radius * s);
        panel.box.style.pad = .{ st.pad * s, st.pad * s, st.pad * s, st.pad * s };
        panel.box.style.gap = st.gap * s;
        panel.box.style.cross_align = .stretch;
        if (st.edge) |e| _ = panel.outline(st.edge_w * s, e);
        if (self.title) |t| {
            _ = try sc.label(panel, .{}, t, st.title_size * s, st.title, st.title_weight, false);
        }
        return panel;
    }
};

test "modal.place：居中、并按占屏比夹紧" {
    const st = Style{ .max_w_ratio = 0.7, .max_h_ratio = 0.8 };
    const r = place(1000, 800, 400, 300, st);
    try std.testing.expectEqual(@as(f32, 400), r.w);
    try std.testing.expectEqual(@as(f32, 300), r.h);
    try std.testing.expectEqual(@as(f32, 300), r.x);
    try std.testing.expectEqual(@as(f32, 250), r.y);

    // 想要 900×900，屏只有 1000×800：被比例夹成 700×640，仍然居中
    const big = place(1000, 800, 900, 900, st);
    try std.testing.expectEqual(@as(f32, 700), big.w);
    try std.testing.expectEqual(@as(f32, 640), big.h);
    try std.testing.expectEqual(@as(f32, 150), big.x);
    try std.testing.expectEqual(@as(f32, 80), big.y);
}

test "modal.draw 能被引用（编译期过一遍函数体）" {
    _ = Modal.draw;
    _ = place;
}
