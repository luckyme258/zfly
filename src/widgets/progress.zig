//! 进度条（Progress）：一条轨道 + 一段按比例填的强调色。
//!
//! 规格照 MyGo `ui/coreProgress` 搬：
//! - 轨道高 `Space(1.5)` = 6、圆角 `Space(0.75)` = 3
//! - `value >= 0`：从左边填 `min(value,1) * 宽`
//! - `value < 0`：不确定态，画一段 30% 宽的游标（MyGo 靠 `AnimationFrame` 扫，
//!   zfly 这周不做动画，所以**静止**停在 35% 处，等动画层落地再让它动）
//!
//! **约束**：zfly 没有"按比例绝对定位"，比例只能在已知宽度下算，所以这里
//! 要么给 `width`，要么在外层给固定宽再让本控件 `grow` 后仍拿不到宽度——
//! 因此固定要求显式宽度（默认 200），不做自适应。

const std = @import("std");
const scene = @import("../scene/scene.zig");
const layout = @import("../layout/layout.zig");

const Node = scene.Node;

pub const Style = struct {
    height: f32 = 6,
    radius: f32 = 3,
    track: [4]f32 = .{ 0.22, 0.22, 0.25, 1 },
    fill: [4]f32 = .{ 0.35, 0.62, 1.0, 1 },
    /// 不确定态游标占轨道的比例
    band: f32 = 0.3,
    band_at: f32 = 0.35,
};

pub const Look = struct {
    width: f32,
    height: f32,
    radius: f32,
    track: [4]f32,
    fill: [4]f32,
    band: f32,
    band_at: f32,
};

pub const Progress = struct {
    /// 0..1；负数 = 不确定态
    value: f32 = 0,
    width: f32 = 200,
    style: Style = .{},

    pub fn resolve(self: Progress, s: f32) Look {
        const st = self.style;
        return .{
            .width = self.width * s,
            .height = st.height * s,
            .radius = st.radius * s,
            .track = st.track,
            .fill = st.fill,
            .band = st.band,
            .band_at = st.band_at,
        };
    }

    /// 填充宽度：确定态按比例，不确定态按 band 比例。
    pub fn fillWidth(self: Progress, lk: Look) f32 {
        if (self.value < 0) return lk.width * lk.band;
        return lk.width * std.math.clamp(self.value, 0, 1);
    }

    pub fn draw(self: Progress, sc: *scene.Scene, parent: ?*Node, s: f32) !*Node {
        const lk = self.resolve(s);
        const track = try sc.box(parent, .{
            .axis = .row,
            .width = lk.width,
            .height = lk.height,
        }, lk.track, lk.radius);

        const w = self.fillWidth(lk);
        if (self.value < 0) {
            // 静止游标：左边留空，右边留空，中间一段
            const left = lk.width * std.math.clamp(lk.band_at, 0, 1 - lk.band);
            const gap = try sc.box(track, .{ .width = left, .height = lk.height }, .{ 0, 0, 0, 0 }, 0);
            _ = gap;
            _ = try sc.box(track, .{ .width = w, .height = lk.height }, lk.fill, lk.radius);
        } else if (w > 0) {
            _ = try sc.box(track, .{ .width = w, .height = lk.height }, lk.fill, lk.radius);
        }
        return track;
    }
};

test "progress.fillWidth：确定态按比例、越界夹紧、负数走 band" {
    const p = Progress{ .value = 0.5, .width = 200 };
    const lk = p.resolve(1.0);
    try std.testing.expectEqual(@as(f32, 100), p.fillWidth(lk));

    // 超过 1 夹到满
    try std.testing.expectEqual(@as(f32, 200), (Progress{ .value = 3, .width = 200 }).fillWidth(lk));
    // 负数 = 不确定态（band 0.3 × 200，浮点有尾巴，按近似比）
    try std.testing.expectApproxEqAbs(@as(f32, 60), (Progress{ .value = -1, .width = 200 }).fillWidth(lk), 1e-3);
}

test "progress.resolve：几何按 MyGo 的 Space 值" {
    const lk = (Progress{}).resolve(1.0);
    try std.testing.expectEqual(@as(f32, 6), lk.height);
    try std.testing.expectEqual(@as(f32, 3), lk.radius);
    try std.testing.expectEqual(@as(f32, 200), lk.width);
}

test "progress.draw 能被引用" {
    _ = Progress.draw;
}
