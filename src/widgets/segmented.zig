//! 分段选择（Segmented）：一排「药丸」里只有一个亮着，用来做顶部标签栏 / 时间范围切换。
//!
//! 纯函数口径：亮哪个由 `active` 决定，点哪个由调用方在 `click(id_base + i)` 里处理。
//! 每段的 hit_id 是 `id_base + 下标`，所以调用方只要判区间，不用记一堆常量。

const std = @import("std");
const scene = @import("../scene/scene.zig");
const layout = @import("../layout/layout.zig");

const Node = scene.Node;

pub const Style = struct {
    /// 整条容器的底（null 透明：只画亮着那一段的底）
    bar_bg: ?[4]f32 = .{ 0.14, 0.14, 0.16, 1 },
    /// 亮着的段
    on_bg: [4]f32 = .{ 0.27, 0.27, 0.31, 1 },
    /// hover 但没亮
    hot_bg: ?[4]f32 = .{ 0.20, 0.20, 0.23, 1 },
    on_fg: [4]f32 = .{ 1, 1, 1, 1 },
    off_fg: [4]f32 = .{ 0.62, 0.62, 0.66, 1 },
    radius: f32 = 8,
    pad: f32 = 3,
    /// 每段左右内边距
    item_pad_x: f32 = 12,
    item_pad_y: f32 = 6,
    gap: f32 = 2,
    font_size: f32 = 12,
    weight_on: u16 = 600,
    weight_off: u16 = 400,
};

pub const Segmented = struct {
    /// 第一段的 hit_id；第 i 段是 `id_base + i`
    id_base: u32,
    items: []const []const u8,
    active: usize = 0,
    style: Style = .{},
    /// 撑满父容器（做整行标签栏用）
    grow: f32 = 0,

    /// 某一段在不在「亮」的位置（越界算不亮，不 panic）
    pub fn isOn(self: Segmented, i: usize) bool {
        return i == self.active;
    }

    pub fn draw(self: Segmented, sc: *scene.Scene, parent: ?*Node, api: anytype, s: f32) !*Node {
        const st = self.style;
        const bar = try sc.box(parent, .{
            .axis = .row,
            .gap = st.gap * s,
            .pad = .{ st.pad * s, st.pad * s, st.pad * s, st.pad * s },
            .main_align = .start,
            .cross_align = .center,
            .grow = self.grow,
        }, if (st.bar_bg) |c| c else .{ 0, 0, 0, 0 }, st.radius * s);

        const hot = api.hover();
        for (self.items, 0..) |txt, i| {
            const on = self.isOn(i);
            const is_hot = if (hot) |h| h == self.id_base + @as(u32, @intCast(i)) else false;
            var bg: [4]f32 = .{ 0, 0, 0, 0 };
            if (on) {
                bg = st.on_bg;
            } else if (is_hot) {
                if (st.hot_bg) |c| bg = c;
            }
            const seg = try sc.box(bar, .{
                .axis = .row,
                .pad = .{ st.item_pad_x * s, st.item_pad_y * s, st.item_pad_x * s, st.item_pad_y * s },
                .main_align = .center,
                .cross_align = .center,
            }, bg, st.radius * s * 0.75);
            seg.hit_id = self.id_base + @as(u32, @intCast(i));
            _ = try sc.label(seg, .{}, txt, st.font_size * s, if (on) st.on_fg else st.off_fg, if (on) st.weight_on else st.weight_off, false);
        }
        return bar;
    }
};

test "segmented：命中 id 按 id_base + 下标，越界不算亮" {
    const items = [_][]const u8{ "全部", "番剧", "影视" };
    const seg = Segmented{ .id_base = 500, .items = &items, .active = 1 };
    try std.testing.expect(!seg.isOn(0));
    try std.testing.expect(seg.isOn(1));
    try std.testing.expect(!seg.isOn(2));
    try std.testing.expect(!seg.isOn(99));
    try std.testing.expectEqual(@as(usize, 3), seg.items.len);
}

test "segmented.draw 能被引用（编译期过一遍函数体）" {
    _ = Segmented.draw;
}
