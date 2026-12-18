//! 勾选开关（Toggle）：一条圆角轨道 + 一个滑到两端的圆点，后面可挂一段文案。
//!
//! 和 `Button` 同一套口径：纯函数、不持状态、不吞事件；「开/关」由调用方传 `on`，
//! 点击由调用方在 `click(id)` 里自己翻转并 `requestFrame()`。

const std = @import("std");
const scene = @import("../scene/scene.zig");
const layout = @import("../layout/layout.zig");

const Node = scene.Node;

pub const Style = struct {
    track_on: [4]f32 = .{ 0.35, 0.62, 1.0, 1 },
    track_off: [4]f32 = .{ 0.28, 0.28, 0.31, 1 },
    track_hot: ?[4]f32 = null,
    knob: [4]f32 = .{ 1, 1, 1, 1 },
    label: [4]f32 = .{ 0.92, 0.92, 0.94, 1 },
    track_w: f32 = 34,
    track_h: f32 = 19,
    /// 圆点相对轨道的内缩
    inset: f32 = 2,
    gap: f32 = 8,
    font_size: f32 = 13,
    weight: u16 = 400,
    dim: f32 = 0.45,
};

pub const Look = struct {
    track: [4]f32,
    knob: [4]f32,
    label: [4]f32,
    track_w: f32,
    track_h: f32,
    inset: f32,
    gap: f32,
    font_size: f32,
    weight: u16,
    clickable: bool,
};

pub const Toggle = struct {
    id: u32,
    /// 轨道右边的文案（null = 只有轨道）
    label: ?[]const u8 = null,
    on: bool = false,
    disabled: bool = false,
    style: Style = .{},

    pub fn resolve(self: Toggle, hot: bool, s: f32) Look {
        const st = self.style;
        if (self.disabled) {
            return .{
                .track = dim(if (self.on) st.track_on else st.track_off, st.dim),
                .knob = dim(st.knob, st.dim),
                .label = dim(st.label, st.dim),
                .track_w = st.track_w * s,
                .track_h = st.track_h * s,
                .inset = st.inset * s,
                .gap = st.gap * s,
                .font_size = st.font_size * s,
                .weight = st.weight,
                .clickable = false,
            };
        }
        var track = if (self.on) st.track_on else st.track_off;
        if (hot) {
            if (st.track_hot) |h| track = h;
        }
        return .{
            .track = track,
            .knob = st.knob,
            .label = st.label,
            .track_w = st.track_w * s,
            .track_h = st.track_h * s,
            .inset = st.inset * s,
            .gap = st.gap * s,
            .font_size = st.font_size * s,
            .weight = st.weight,
            .clickable = true,
        };
    }

    pub fn draw(self: Toggle, sc: *scene.Scene, parent: ?*Node, api: anytype, s: f32) !*Node {
        const hot = if (api.hover()) |h| h == self.id else false;
        return self.drawWith(sc, parent, hot, s);
    }

    pub fn drawWith(self: Toggle, sc: *scene.Scene, parent: ?*Node, hot: bool, s: f32) !*Node {
        const lk = self.resolve(hot, s);
        const row = try sc.box(parent, .{
            .axis = .row,
            .gap = lk.gap,
            .cross_align = .center,
        }, .{ 0, 0, 0, 0 }, 0);
        if (lk.clickable) row.hit_id = self.id;
        row.tabbable = true;

        const track = try sc.box(row, .{
            .axis = .row,
            .width = lk.track_w,
            .height = lk.track_h,
            .pad = .{ lk.inset, 0, lk.inset, 0 },
            .main_align = if (self.on) .end else .start,
            .cross_align = .center,
        }, lk.track, lk.track_h / 2);
        // 圆点：正方形，边长 = 轨道高 - 2*内缩；靠 main_align 贴到两端
        const knob = @max(1, lk.track_h - lk.inset * 2);
        _ = try sc.box(track, .{ .width = knob, .height = knob }, lk.knob, knob / 2);

        if (self.label) |txt| {
            _ = try sc.label(row, .{}, txt, lk.font_size, lk.label, lk.weight, false);
        }
        return row;
    }
};

fn dim(c: [4]f32, k: f32) [4]f32 {
    return .{ c[0] * k, c[1] * k, c[2] * k, c[3] * k };
}

test "toggle.resolve：开/关取不同轨道色，禁用不可点且变暗" {
    const t = Toggle{ .id = 3, .on = true };
    const on = t.resolve(false, 1.0);
    try std.testing.expectEqual(t.style.track_on, on.track);
    try std.testing.expect(on.clickable);

    const off = (Toggle{ .id = 3, .on = false }).resolve(false, 1.0);
    try std.testing.expectEqual(t.style.track_off, off.track);

    const d = (Toggle{ .id = 3, .on = true, .disabled = true }).resolve(true, 1.0);
    try std.testing.expect(!d.clickable);
    try std.testing.expect(d.track[0] < on.track[0]);
    try std.testing.expectEqual(t.style.track_w * 2.0, t.resolve(false, 2.0).track_w);
}

test "toggle.draw 能被引用（编译期就把函数体过一遍）" {
    _ = Toggle.draw;
    _ = Toggle.drawWith;
}
