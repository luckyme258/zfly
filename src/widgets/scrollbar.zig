//! 滚动条（Scrollbar）：照 MyGo `scrollbar.go` + `paint.go:scrollThumb()` 的规格搬。
//!
//! MyGo 里滚动条的几何只有一条函数：
//!
//! ```go
//! inner := max(track-2*inset, 0)
//! thumb := min(max(inner*view/content, minLength), inner)
//! at    := travel * offset/(content-view)     // travel = inner - thumb
//! ```
//!
//! 这儿把它抽成纯函数，不起窗就能测（`thumbLen` / `thumbAt` / `offsetAt` 互为反函数），
//! 画的部分只负责把这两个数摆进一根列里：**上留白 + 滑块 + 下撑满**。
//!
//! 和 MyGo 一样的几处细节：
//! - 内容不比视口长就不画（`scrolls()` 为 false），也不吃命中；
//! - 滑块有最短长度（默认 24 DIP），内容再长也不会缩成一根线；
//! - 两端留 2 DIP（`flush = true` 时可贴到底，VS Code 那种）；
//! - 拖拽时滑块朝视口方向各涨 2px、圆角 +1（MyGo 的 `scrollThumbFill`），
//!   前提是轨道比滑块宽——窄轨就不涨，只变色。
//!
//! 用法（列里摆）：
//! ```zig
//! const bar = scrollbar.Bar{ .track_h = 384 * s, .view = 384 * s, .content = 5000 * 32 * s, .offset = scroll };
//! const d = try scrollbar.draw(sc, body, bar, s, .{ .hovered = hot, .dragging = drag },
//!     .{ .track = 4307, .thumb = 4308 });
//! ```
//! 拖拽：`bar.offsetAt(s, y - track_y)` 直接把鼠标 y 换成滚动量（`y` 是抓取点偏移修正后的）。

const std = @import("std");
const scene = @import("../scene/scene.zig");

const Node = scene.Node;

pub const Style = struct {
    /// 轨道宽（也是命中区宽度），DIP
    track_w: f32 = 12,
    /// 滑块宽，DIP
    thumb_w: f32 = 6,
    /// 滑块圆角；0 = 滑块宽的一半
    radius: f32 = 0,
    /// 滑块最短长度，DIP（MyGo 默认 24）
    min_len: f32 = 24,
    /// 两端不留 2 DIP 空档（VS Code 的贴边样式）
    flush: bool = false,
    /// 轨道底色；alpha 为 0 就不画（MyGo 默认轨道透明）
    track: [4]f32 = .{ 0, 0, 0, 0 },
    thumb: [4]f32 = .{ 0.45, 0.47, 0.52, 0.55 },
    hover: [4]f32 = .{ 0.55, 0.57, 0.62, 0.78 },
    active: [4]f32 = .{ 0.62, 0.65, 0.72, 0.95 },

    /// 滑块与轨道两端的空档（设备像素）
    pub fn inset(self: Style, s: f32) f32 {
        return if (self.flush) 0 else 2 * s;
    }

    /// 解析出的滑块圆角：0 按半宽算
    pub fn radiusOf(self: Style, s: f32) f32 {
        return if (self.radius > 0) self.radius * s else self.thumb_w * s * 0.5;
    }
};

pub const State = struct {
    hovered: bool = false,
    dragging: bool = false,
};

/// 轨道上的位置（相对轨道顶）与长度，设备像素。
pub const Geom = struct {
    at: f32,
    len: f32,
};

pub const Ids = struct {
    track: u32 = 0,
    thumb: u32 = 0,
};

pub const Axis = enum { vertical, horizontal };

pub const Bar = struct {
    /// 沿轴方向的轨道长度（竖 = 轨道高，横 = 轨道宽），设备像素
    track_h: f32,
    /// 视口沿轴方向的长度
    view: f32,
    /// 内容沿轴方向的总长度
    content: f32,
    /// 已滚动量
    offset: f32 = 0,
    /// 摆放方向：竖排（右侧那根）/ 横排（底部那根）。几何函数和轴无关，
    /// 只有 `draw` 按它决定是列还是行。
    axis: Axis = .vertical,
    style: Style = .{},
    /// 滑块长度的非线性指数（0.8 那种"长内容也别缩成一根线"的观感）。
    /// 1.0 = 按比例（MyGo 默认 / 本控件默认），侧栏那套老参数是 0.85 左右。
    bias: f32 = 1.0,

    /// 有地方滚才画
    pub fn scrolls(self: Bar) bool {
        return self.content > self.view + 0.5;
    }

    fn innerLen(self: Bar, s: f32) f32 {
        return @max(self.track_h - 2 * self.style.inset(s), 0);
    }

    /// 滑块长度：视口占内容的比例，夹在 [min_len, inner] 之间
    pub fn thumbLen(self: Bar, s: f32) f32 {
        const inner = self.innerLen(s);
        if (inner <= 0 or self.content <= 0) return 0;
        const ratio = self.view / self.content;
        const raw = inner * std.math.pow(f32, ratio, self.bias);
        return std.math.clamp(raw, @min(self.style.min_len * s, inner), inner);
    }

    /// 滑块相对轨道顶的位置：offset 在可滚范围里的比例 × 可走距离
    pub fn thumbAt(self: Bar, s: f32) f32 {
        const inset = self.style.inset(s);
        const inner = self.innerLen(s);
        const len = self.thumbLen(s);
        const travel = inner - len;
        const reach = self.content - self.view;
        if (travel <= 0 or reach <= 0) return inset;
        return inset + std.math.clamp(travel * self.offset / reach, 0, travel);
    }

    pub fn geom(self: Bar, s: f32) Geom {
        return .{ .at = self.thumbAt(s), .len = self.thumbLen(s) };
    }

    /// 拖动：把滑块起点放到 `y_local`（相对轨道顶）时应对应的滚动量
    pub fn offsetAt(self: Bar, s: f32, y_local: f32) f32 {
        const inner = self.innerLen(s);
        const len = self.thumbLen(s);
        const travel = inner - len;
        const reach = self.content - self.view;
        if (travel <= 0 or reach <= 0) return 0;
        const t = std.math.clamp((y_local - self.style.inset(s)) / travel, 0, 1);
        return t * reach;
    }

    /// 轨道空白处点一下：往那头翻一屏（MyGo 的滚动容器按视口高翻页）
    pub fn pageTo(self: Bar, s: f32, y_local: f32) f32 {
        const half = self.thumbAt(s) + self.thumbLen(s) * 0.5;
        const step = @max(self.view * 0.9, 1);
        return std.math.clamp(self.offset + (if (y_local < half) -step else step), 0, @max(self.content - self.view, 0));
    }

    fn thumbColor(self: Bar, st: State) [4]f32 {
        const s = self.style;
        if (st.dragging) return s.active;
        if (st.hovered) return s.hover;
        return s.thumb;
    }
};

pub const Drawn = struct {
    rail: *Node,
    thumb: *Node,
};

/// 在父容器里画一根滚动条（竖的摆进列/行都行，横的要摆进一个"行"容器）。
/// 不滚时返回 null，且不占布局（调用方要占位就自己补个等宽 spacer）。
pub fn draw(sc: *scene.Scene, parent: ?*Node, bar: Bar, s: f32, st: State, ids: Ids) !?Drawn {
    if (!bar.scrolls()) return null;
    const sty = bar.style;
    const g = bar.geom(s);
    const vert = bar.axis == .vertical;

    const track_bg = if (sty.track[3] > 0) sty.track else [4]f32{ 0, 0, 0, 0 };
    const rail = try sc.box(parent, .{
        .axis = if (vert) .column else .row,
        .width = if (vert) sty.track_w * s else bar.track_h,
        .height = if (vert) bar.track_h else sty.track_w * s,
        .cross_align = .center,
    }, track_bg, sty.track_w * s * 0.5);
    rail.hit_id = ids.track;

    if (g.at > 0) _ = if (vert) try sc.spacer(rail, g.at) else try sc.box(rail, .{ .width = g.at }, .{ 0, 0, 0, 0 }, 0);

    // 拖拽时朝视口中心方向各涨 2px（轨道够宽才涨），圆角 +1
    const grow = st.dragging and sty.thumb_w + 2 <= sty.track_w;
    const tw = (sty.thumb_w + (if (grow) @as(f32, 4) else 0)) * s;
    const thumb = try sc.box(rail, .{
        .width = if (vert) tw else g.len,
        .height = if (vert) g.len else tw,
    }, bar.thumbColor(st), sty.radiusOf(s) + (if (grow) s else 0));
    thumb.hit_id = ids.thumb;

    const below = bar.track_h - g.at - g.len;
    if (below > 0) _ = if (vert) try sc.spacer(rail, below) else try sc.box(rail, .{ .width = below }, .{ 0, 0, 0, 0 }, 0);
    return .{ .rail = rail, .thumb = thumb };
}

test "scrollbar：滑块长度按比例、夹最短与轨道长" {
    const s = 1.0;
    const bar = Bar{ .track_h = 400, .view = 400, .content = 8000 };
    // 视口占 1/20 → 20，但最短 24
    try std.testing.expectEqual(@as(f32, 24), bar.thumbLen(s));
    const half = Bar{ .track_h = 400, .view = 400, .content = 800 };
    // 内长 396 × 一半 = 198（两端各留 2 DIP 的空档要在比例之前先扣掉）
    try std.testing.expectEqual(@as(f32, 198), half.thumbLen(s));
    // 内容不够一屏：不画、也不吃命中
    const none = Bar{ .track_h = 400, .view = 400, .content = 400 };
    try std.testing.expect(!none.scrolls());
    // 视口与内容相等时滑块长 = 轨道内长
    try std.testing.expectEqual(@as(f32, 396), none.thumbLen(s));
}

test "scrollbar：滑块位置跟着 offset 走，到顶到底贴边" {
    const s = 1.0;
    const bar = Bar{ .track_h = 400, .view = 200, .content = 800 };
    // inner 396、滑块 99、可走 297
    try std.testing.expectEqual(@as(f32, 99), bar.thumbLen(s));
    try std.testing.expectEqual(@as(f32, 2), bar.thumbAt(s));
    const mid = Bar{ .track_h = 400, .view = 200, .content = 800, .offset = 300 };
    try std.testing.expectApproxEqAbs(@as(f32, 2 + 148.5), mid.thumbAt(s), 0.01);
    const bottom = Bar{ .track_h = 400, .view = 200, .content = 800, .offset = 600 };
    try std.testing.expectApproxEqAbs(@as(f32, 299), bottom.thumbAt(s), 0.01);
}

test "scrollbar：offsetAt 与 thumbAt 互逆，且夹住两端" {
    const s = 1.0;
    const bar = Bar{ .track_h = 400, .view = 200, .content = 800 };
    var off: f32 = 0;
    while (off <= 600) : (off += 75) {
        const b = Bar{ .track_h = 400, .view = 200, .content = 800, .offset = off };
        const back = bar.offsetAt(s, b.thumbAt(s));
        try std.testing.expectApproxEqAbs(off, back, 0.01);
    }
    // 拖到轨道顶上方 / 底下方都夹住
    try std.testing.expectEqual(@as(f32, 0), bar.offsetAt(s, -100));
    try std.testing.expectEqual(@as(f32, 600), bar.offsetAt(s, 9999));
    // 不可滚时拖动无效
    const fixed = Bar{ .track_h = 400, .view = 400, .content = 400 };
    try std.testing.expectEqual(@as(f32, 0), fixed.offsetAt(s, 200));
}

test "scrollbar：点轨道翻一屏，夹在两端" {
    const s = 1.0;
    const bar = Bar{ .track_h = 400, .view = 200, .content = 2000, .offset = 600 };
    const down = bar.pageTo(s, 380);
    try std.testing.expect(down > 600);
    try std.testing.expectApproxEqAbs(@as(f32, 600 + 180), down, 0.01);
    const up = bar.pageTo(s, 4);
    try std.testing.expectApproxEqAbs(@as(f32, 420), up, 0.01);
    // 顶到底不会越界
    const top = Bar{ .track_h = 400, .view = 200, .content = 2000, .offset = 0 };
    try std.testing.expectEqual(@as(f32, 0), top.pageTo(s, 4));
    const end = Bar{ .track_h = 400, .view = 200, .content = 2000, .offset = 1800 };
    try std.testing.expectEqual(@as(f32, 1800), end.pageTo(s, 380));
}

test "scrollbar：flush 去掉两端空档，半径默认半宽" {
    const s = 1.0;
    const st = Style{ .flush = true };
    const bar = Bar{ .track_h = 400, .view = 200, .content = 800, .offset = 600, .style = st };
    // flush：inner 400、滑块 100、贴到底 = 300
    try std.testing.expectApproxEqAbs(@as(f32, 300), bar.thumbAt(s), 0.01);
    try std.testing.expectEqual(@as(f32, 0), st.inset(s));
    try std.testing.expectEqual(@as(f32, 3), st.radiusOf(s));
}
