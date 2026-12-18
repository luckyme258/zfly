//! 滑块（Slider）：一条轨道 + 一个可拖的圆角块。
//!
//! 规格照 MyGo `ui/slider` / `value_input.go:sliderInput` 搬：
//! - 轨道高 `Space(1.5)` = 6、圆角一半 = 3
//! - knob 宽 `Space(5)` = 20、高 `Space(4)` = 16
//! - knob 的水平行程 = `宽 - knob 宽`，**半个 knob 嵌在两端内边距里**
//!   （MyGo 原话："half of it inside the padding on each side"）
//! - 拖动/点击轨道：`value = lo + clamp((x - kw/2) / (宽 - kw), 0, 1) * (hi - lo)`
//!
//! **键盘部分暂不实现**（还没有焦点链），但语义照抄留档：
//! 不指定 step 时 step = (hi - lo) / 100；←/→ 按 step 走；Home/End 到两端；
//! 值必须 `snap()` 到 step 与 lo 的小数位，避免 0.1 累加出浮点尾巴。
//!
//! **约束**：和 Progress 一样，比例布局要已知宽度，所以必须给显式 `width`。

const std = @import("std");
const scene = @import("../scene/scene.zig");
const layout = @import("../layout/layout.zig");

const Node = scene.Node;

pub const Style = struct {
    height: f32 = 20,
    track_h: f32 = 6,
    knob_w: f32 = 20,
    knob_h: f32 = 16,
    track: [4]f32 = .{ 0.24, 0.24, 0.27, 1 },
    track_hot: ?[4]f32 = null,
    fill: [4]f32 = .{ 0.35, 0.62, 1.0, 1 },
    knob: [4]f32 = .{ 0.96, 0.96, 0.97, 1 },
    knob_hot: ?[4]f32 = null,
    dim: f32 = 0.45,
};

pub const Look = struct {
    width: f32,
    height: f32,
    track_h: f32,
    knob_w: f32,
    knob_h: f32,
    track: [4]f32,
    fill: [4]f32,
    knob: [4]f32,
    clickable: bool,
};

pub const Slider = struct {
    id: u32,
    /// 当前值（归调用方持有）
    value: f32 = 0,
    lo: f32 = 0,
    hi: f32 = 1,
    width: f32 = 200,
    disabled: bool = false,
    style: Style = .{},

    pub fn frac(self: Slider) f32 {
        if (self.hi <= self.lo) return 0;
        return std.math.clamp((self.value - self.lo) / (self.hi - self.lo), 0, 1);
    }

    /// 客户区 x（相对控件左边）→ 值。
    pub fn valueAt(self: Slider, lk: Look, x: f32) f32 {
        const span = @max(1, lk.width - lk.knob_w);
        const f = std.math.clamp((x - lk.knob_w / 2) / span, 0, 1);
        return self.lo + f * (self.hi - self.lo);
    }

    pub fn resolve(self: Slider, hot: bool, s: f32) Look {
        const st = self.style;
        var track = st.track;
        var knob = st.knob;
        if (hot) {
            if (st.track_hot) |h| track = h;
            if (st.knob_hot) |h| knob = h;
        }
        if (self.disabled) {
            track = dim(st.track, st.dim);
            knob = dim(st.knob, st.dim);
        }
        return .{
            .width = self.width * s,
            .height = st.height * s,
            .track_h = st.track_h * s,
            .knob_w = st.knob_w * s,
            .knob_h = st.knob_h * s,
            .track = track,
            .fill = if (self.disabled) dim(st.fill, st.dim) else st.fill,
            .knob = knob,
            .clickable = !self.disabled,
        };
    }

    pub fn draw(self: Slider, sc: *scene.Scene, parent: ?*Node, api: anytype, s: f32) !*Node {
        const hot = if (api.hover()) |h| h == self.id else false;
        return self.drawWith(sc, parent, hot, s);
    }

    pub fn drawWith(self: Slider, sc: *scene.Scene, parent: ?*Node, hot: bool, s: f32) !*Node {
        const lk = self.resolve(hot, s);
        const f = self.frac();

        // 外层：整条 20 高的可点区域（轨道只有 6 高，但点击要覆盖整个高度）
        const outer = try sc.box(parent, .{
            .axis = .row,
            .width = lk.width,
            .height = lk.height,
            .cross_align = .center,
        }, .{ 0, 0, 0, 0 }, 0);
        if (lk.clickable) outer.hit_id = self.id;
        outer.tabbable = true;

        // 轨道：lining 自己就是轨道底色，左右各留半个 knob 的内边距
        const track = try sc.box(outer, .{
            .axis = .row,
            .width = lk.width,
            .height = lk.track_h,
            .pad = .{ lk.knob_w / 2, 0, lk.knob_w / 2, 0 },
            .cross_align = .center,
        }, lk.track, lk.track_h / 2);

        const span = @max(0, lk.width - lk.knob_w);
        const fill_w = span * f;
        if (fill_w > 0) {
            _ = try sc.box(track, .{ .width = fill_w, .height = lk.track_h }, lk.fill, lk.track_h / 2);
        }
        // knob：高过轨道，靠 cross_align center 上下溢出各 (knob_h - track_h)/2
        _ = try sc.box(track, .{
            .width = lk.knob_w,
            .height = lk.knob_h,
        }, lk.knob, lk.knob_w * 0.4);
        return outer;
    }
};

fn dim(c: [4]f32, k: f32) [4]f32 {
    return .{ c[0] * k, c[1] * k, c[2] * k, c[3] * k };
}

test "slider.frac：按 lo/hi 归一化并夹紧" {
    const s = Slider{ .id = 1, .value = 0.25, .lo = 0, .hi = 1 };
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), s.frac(), 1e-6);
    try std.testing.expectEqual(@as(f32, 0), (Slider{ .id = 1, .value = -5 }).frac());
    try std.testing.expectEqual(@as(f32, 1), (Slider{ .id = 1, .value = 9, .hi = 1 }).frac());
    // hi == lo 时不除零
    try std.testing.expectEqual(@as(f32, 0), (Slider{ .id = 1, .lo = 3, .hi = 3 }).frac());
}

test "slider.valueAt：半个 knob 的内边距要算进去，两端要夹紧" {
    const s = Slider{ .id = 1, .lo = 0, .hi = 100, .width = 220 };
    const lk = s.resolve(false, 1.0);
    // 左端：x = knob_w/2 → lo
    try std.testing.expectApproxEqAbs(@as(f32, 0), s.valueAt(lk, lk.knob_w / 2), 1e-4);
    // 右端：x = W - knob_w/2 → hi
    try std.testing.expectApproxEqAbs(@as(f32, 100), s.valueAt(lk, lk.width - lk.knob_w / 2), 1e-4);
    // 越界夹紧
    try std.testing.expectApproxEqAbs(@as(f32, 0), s.valueAt(lk, -40), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 100), s.valueAt(lk, 9999), 1e-4);
}

test "slider.resolve：禁用不可点且变暗，几何照 MyGo" {
    const s = Slider{ .id = 1 };
    const lk = s.resolve(false, 1.0);
    try std.testing.expectEqual(@as(f32, 6), lk.track_h);
    try std.testing.expectEqual(@as(f32, 20), lk.knob_w);
    try std.testing.expectEqual(@as(f32, 16), lk.knob_h);
    try std.testing.expect(lk.clickable);

    const d = (Slider{ .id = 1, .disabled = true }).resolve(true, 1.0);
    try std.testing.expect(!d.clickable);
    try std.testing.expect(d.knob[0] < lk.knob[0]);
}

test "slider.draw 能被引用" {
    _ = Slider.draw;
    _ = Slider.drawWith;
}
