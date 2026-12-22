//! 虚拟滚动列表（VirtualList）：**只建可见行**。
//!
//! MyGo 的 `list.go` 有 76KB，其中虚拟化之外的绝大部分是布局缓存与测量复用；
//! 真正决定"能不能扛住几千行"的只有三件事，这里把它们抽成纯几何函数，不起窗就能测：
//!
//! 1. **可见区间**：`range()` 按 `scroll` 和 `view_h` 算出 `[first, last)`，
//!    上下各多建 `overscan` 行，避免快速滚动时露白；
//! 2. **滚动夹紧**：`maxScroll()` / `clamp()` 保证 `0 <= scroll <= 内容高 - 视口高`，
//!    内容不够高时恒为 0（不出现"能滚但没有内容"的空转）；
//! 3. **选中跟滚**：`reveal()` 复用 `listnav.reveal` 的规则（选中在上方贴顶、在下方贴底），
//!    再夹一次边界——这是键盘导航手感的关键。
//!
//! 建树部分照 zfly 既有做法：一个 `clips = true` + `scroll_y = scroll` 的定高容器，
//! 里面放「上占位 + 可见行 + 下占位」，占位保证内容总高不变（滚动条比例才正确）。
//!
//! 用法：
//! ```zig
//! const vl = vlist.VirtualList{ .id_base = 5000, .count = 10000, .view_h = 400, .scroll = scroll };
//! _ = try vl.draw(sc, body, api, s, ctx, struct {
//!     fn row(c: *Ctx, sc2: *scene.Scene, node: *scene.Node, i: usize, hot: bool, sel: bool) !void {
//!         _ = try sc2.label(node, .{}, c.names[i], 13 * c.s, .{0.9,0.9,0.9,1}, 400, false);
//!     }
//! }.row);
//! ```
//! 点击用 `vl.indexAt(hit_id)` 反查行下标。

const std = @import("std");
const scene = @import("../scene/scene.zig");
const listnav = @import("listnav.zig");
const scrollbar = @import("scrollbar.zig");

const Node = scene.Node;

/// 可见区间，`last` 为开区间（`for (first..last)` 正好）。
pub const Range = struct {
    first: usize,
    last: usize,

    pub fn len(self: Range) usize {
        return self.last - self.first;
    }
};

/// 前缀和里二分：返回坐标 `y` 落在的行下标（`off` 长度 `count + 1`、单调不减）。
/// 手写而不用标准库的 upperBound，一是省一次比较闭包，二是避免 Zig 版本间签名变动。
fn rowAtY(off: []const f32, y: f32) usize {
    const n = off.len - 1;
    if (n == 0) return 0;
    var lo: usize = 0;
    var hi: usize = n;
    while (hi - lo > 1) {
        const mid = lo + (hi - lo) / 2;
        if (off[mid] <= y) lo = mid else hi = mid;
    }
    return @min(lo, n - 1);
}

pub const Style = struct {
    row_h: f32 = 32,
    /// 视口高。**必须显式给**：建树时还没有 solve，拿不到父容器的实际高度。
    /// 给 0 表示"不虚拟化"，容器高 = 内容高，全部行都建。
    view_h: f32 = 0,
    /// 视口外的余量行数（快速滚动时不露白）
    overscan: u32 = 2,
    radius: f32 = 8,
    radius_row: f32 = 6,
    bg: [4]f32 = .{ 0, 0, 0, 0 },
    row_bg: [4]f32 = .{ 0, 0, 0, 0 },
    row_bg_hot: [4]f32 = .{ 0.20, 0.21, 0.24, 1 },
    row_bg_sel: [4]f32 = .{ 0.22, 0.35, 0.58, 1 },
    /// 右侧滚动条样式；null = 不画（旧行为）
    bar: ?scrollbar.Style = null,
};

/// 滚动条画完之后的几何：solve 之后读 `rail`/`thumb` 的 rect 才能算拖拽比例。
pub const BarOut = struct {
    rail: ?*Node = null,
    thumb: ?*Node = null,
    view_h: f32 = 0,
    max_scroll: f32 = 0,
};

pub const VirtualList = struct {
    /// 第 i 行的 id 是 `id_base + i`
    id_base: u32,
    count: usize,
    /// **不定高前缀和**（DIP，长度必须是 `count + 1`）。
    ///
    /// `offsets[i]` = 第 i 行的顶边坐标，`offsets[count]` = 内容总高。
    /// 非空时 `row_h` 只作为"不虚拟化时的兜底"，实际行高以差值取；
    /// `range()` 走二分、`reveal()` 按精确边界滚、`draw()` 用它摆占位。
    ///
    /// 由业务侧维护，理由：只有业务知道一条聊天消息多高（要用
    /// `scene.measureText` 先量）。框架不替业务猜高度，也不把一份高度表复制两遍。
    /// **单位**：这里和 `row_h` 一样是 DIP；而 `measureText` 返回**像素**，
    /// 累加时记得除 `s`（`offsets[i + 1] = offsets[i] + m.h / s + gap`）。
    /// 尾追加是 O(1) 摊销（只有一个元素变），所以聊天场景不需要重排整表。
    ///
    /// 长度不对时 `range()` 退回"全建"（宁可慢，不能越界崩）。
    offsets: ?[]const f32 = null,
    scroll: f32 = 0,
    selected: ?usize = null,
    style: Style = .{},
    /// 滚动条的两个命中 id（0 = 不接管命中）
    bar_ids: scrollbar.Ids = .{},
    /// 画完把轨道/滑块节点回填给它，调用方 solve 之后读 rect
    bar_out: ?*BarOut = null,
    /// 正在拖滑块（控件只用来变色/涨宽，拖拽本身归调用方）
    bar_drag: bool = false,
    /// 第三十批：把**列表本体**标成一个 Tab 停靠点。非 0 时给内容盒挂上
    /// `hit_id = list_id / tabbable / role = ROLE_SYSTEM_LIST`——整张列表是一个
    /// 焦点，行内用 ↑↓ 走（行本身不是停靠点）。0 = 不参与焦点链（旧行为）。
    list_id: u32 = 0,
    /// 这个停靠点的无障碍名字（读屏念"文件列表"这类）
    list_label: []const u8 = "",
    /// 停靠点的无障碍角色，默认 `ROLE_SYSTEM_LIST`（0x21）
    list_role: u32 = 0x00000021,

    /// offsets 可用（长度对得上 count+1）时才走不定高
    fn hasOffsets(self: VirtualList) bool {
        if (self.offsets) |off| return off.len == self.count + 1;
        return false;
    }

    /// 第 i 行的顶边（像素）
    fn rowTop(self: VirtualList, s: f32, i: usize) f32 {
        if (self.hasOffsets()) return self.offsets.?[i] * s;
        return self.style.row_h * s * @as(f32, @floatFromInt(i));
    }

    /// 第 i 行的高（像素）
    fn rowH(self: VirtualList, s: f32, i: usize) f32 {
        if (self.hasOffsets()) {
            const off = self.offsets.?;
            return (off[i + 1] - off[i]) * s;
        }
        return self.style.row_h * s;
    }

    /// 内容总高
    pub fn contentH(self: VirtualList, s: f32) f32 {
        if (self.hasOffsets()) return self.offsets.?[self.count] * s;
        return @as(f32, @floatFromInt(self.count)) * self.style.row_h * s;
    }

    /// 视口高；`view_h = 0` 时等于内容高（即不裁）
    pub fn viewH(self: VirtualList, s: f32) f32 {
        const vh = self.style.view_h * s;
        return if (vh > 0) vh else self.contentH(s);
    }

    /// 最大滚动量：内容不够一屏时恒为 0。
    pub fn maxScroll(self: VirtualList, s: f32) f32 {
        return @max(0, self.contentH(s) - self.viewH(s));
    }

    /// 把任意 scroll 夹回合法区间（负值也归零）。
    pub fn clamp(self: VirtualList, s: f32, v: f32) f32 {
        if (self.count == 0) return 0;
        return std.math.clamp(v, 0, self.maxScroll(s));
    }

    /// 滚轮/拖动：`dy > 0` 表示内容上移（露出下面的行），与 Win32 `WM_MOUSEWHEEL` 取反后一致。
    pub fn by(self: VirtualList, s: f32, v: f32, dy: f32) f32 {
        return self.clamp(s, v + dy);
    }

    /// 选中行滚进可见区（键盘 ↑↓ / Home / End 之后调用），规则同 MyGo。
    pub fn reveal(self: VirtualList, s: f32, v: f32, idx: usize) f32 {
        if (self.hasOffsets() and idx < self.count) {
            // 不定高：在上方就贴顶，在下方就贴底，都在界内就不动
            const off = self.offsets.?;
            const vh = self.viewH(s);
            const top = off[idx] * s;
            const bot = off[idx + 1] * s;
            var nv = v;
            if (top < nv) {
                nv = top;
            } else if (bot > nv + vh) {
                nv = bot - vh;
            }
            return self.clamp(s, nv);
        }
        const row_h = self.style.row_h * s;
        return self.clamp(s, listnav.reveal(v, row_h, self.viewH(s), idx));
    }

    /// 可见区间：按 scroll 切，再上下各放 `overscan` 行。
    pub fn range(self: VirtualList, s: f32) Range {
        if (self.count == 0) return .{ .first = 0, .last = 0 };
        if (self.style.view_h <= 0) return .{ .first = 0, .last = self.count };

        // 不定高：前缀和二分定位首行，再线性走到越过视口（visible 行数通常 < 50，不用二分尾）
        if (self.hasOffsets()) {
            const off = self.offsets.?;
            const inv: f32 = if (s > 0) 1.0 / s else 1.0;
            const vh_px = self.viewH(s);
            const total_px = off[self.count] * s;
            const sc = std.math.clamp(self.scroll, 0, @max(0, total_px - vh_px));
            const y = sc * inv;
            const vh = vh_px * inv;
            var first = rowAtY(off, y);
            var last = first + 1;
            const bottom = y + vh;
            while (last < self.count and off[last] < bottom) last += 1;

            const ov = self.style.overscan;
            first = if (first > ov) first - ov else 0;
            last = @min(self.count, last + ov);
            if (last <= first) last = @min(self.count, first + 1);
            return .{ .first = @min(first, self.count), .last = last };
        }

        const row_h = self.style.row_h * s;
        if (row_h <= 0) return .{ .first = 0, .last = @min(self.count, 1) };

        const sc = self.clamp(s, self.scroll);
        const vh = self.viewH(s);
        const first_f = @floor(sc / row_h);
        const span_f = @ceil(vh / row_h);
        var first: usize = if (first_f > 0) @intFromFloat(first_f) else 0;
        var last: usize = first + (if (span_f > 0) @as(usize, @intFromFloat(span_f)) else 0) + 1;

        const ov = self.style.overscan;
        first = if (first > ov) first - ov else 0;
        last = @min(self.count, last + ov);
        if (last <= first) last = @min(self.count, first + 1);
        return .{ .first = @min(first, self.count), .last = last };
    }

    /// 命中 id → 行下标（不在本列表范围内返回 null）。
    pub fn indexAt(self: VirtualList, id: u32) ?usize {
        if (id < self.id_base) return null;
        const i = id - self.id_base;
        if (i >= self.count) return null;
        return i;
    }

    /// 建树：定高裁剪容器 + 上占位 + 可见行 + 下占位。
    /// `rowFn(ctx, sc, row_node, index, hot, selected)` 负责往行里塞内容。
    pub fn draw(self: VirtualList, sc: *scene.Scene, parent: ?*Node, api: anytype, s: f32, ctx: anytype, comptime rowFn: anytype) !*Node {
        const st = self.style;
        const hov = api.hover();

        // 有滚动条时外面套一层行：[列表本体 grow=1][滚动条 固定宽]
        const vh = self.viewH(s);
        const bar_on = st.bar != null and self.maxScroll(s) > 0;
        const wrap = if (bar_on)
            try sc.box(parent, .{
                .axis = .row,
                .height = vh,
                .cross_align = .stretch,
            }, .{ 0, 0, 0, 0 }, st.radius)
        else
            null;

        const box = try sc.box(wrap orelse parent, .{
            .axis = .column,
            .height = vh,
            .cross_align = .stretch,
            .grow = if (bar_on) 1 else 0,
        }, st.bg, st.radius);
        box.clips = true;
        box.scroll_y = self.clamp(s, self.scroll);
        // 列表本体是焦点停靠点：焦点环贴着列表（不含右侧滚动条），点空白也落在它身上
        if (self.list_id != 0) {
            box.hit_id = self.list_id;
            box.tabbable = true;
            box.text = self.list_label;
            box.role = self.list_role;
        }

        const rg = self.range(s);

        // 上占位：撑出"已滚过去"的高度（不定高时取前缀和里的绝对位置）
        if (rg.first > 0) {
            _ = try sc.box(box, .{
                .width = 0,
                .height = self.rowTop(s, rg.first),
            }, .{ 0, 0, 0, 0 }, 0);
        }

        var i = rg.first;
        while (i < rg.last) : (i += 1) {
            const id = self.id_base + @as(u32, @intCast(i));
            const hot = if (hov) |h| h == id else false;
            const sel = if (self.selected) |v| v == i else false;
            const bg = if (sel) st.row_bg_sel else if (hot) st.row_bg_hot else st.row_bg;

            const row = try sc.box(box, .{
                .axis = .row,
                .height = self.rowH(s, i),
                .cross_align = .center,
            }, bg, st.radius_row);
            row.hit_id = id;
            try rowFn(ctx, sc, row, i, hot, sel);
        }

        // 下占位：保证内容总高 = contentH（滚动条比例才对）
        if (rg.last < self.count) {
            _ = try sc.box(box, .{
                .width = 0,
                .height = self.contentH(s) - self.rowTop(s, rg.last),
            }, .{ 0, 0, 0, 0 }, 0);
        }

        // 滚动条：轨道长 = 视口高，比例/位置全交给 scrollbar 的纯函数
        if (wrap) |w| {
            const sty = st.bar.?;
            const hovered = if (self.bar_ids.thumb != 0) (hov orelse 0) == self.bar_ids.thumb else false;
            const bar = scrollbar.Bar{
                .track_h = vh,
                .view = vh,
                .content = self.contentH(s),
                .offset = self.clamp(s, self.scroll),
                .style = sty,
            };
            const d = try scrollbar.draw(sc, w, bar, s, .{ .hovered = hovered, .dragging = self.bar_drag }, self.bar_ids);
            if (self.bar_out) |o| {
                if (d) |dd| {
                    o.rail = dd.rail;
                    o.thumb = dd.thumb;
                }
                o.view_h = vh;
                o.max_scroll = self.maxScroll(s);
            }
        }
        return wrap orelse box;
    }
};

test "vlist：内容高、视口高、最大滚动" {
    const vl = VirtualList{ .id_base = 1, .count = 100, .style = .{ .row_h = 20, .view_h = 200 } };
    try std.testing.expectEqual(@as(f32, 2000), vl.contentH(1.0));
    try std.testing.expectEqual(@as(f32, 200), vl.viewH(1.0));
    try std.testing.expectEqual(@as(f32, 1800), vl.maxScroll(1.0));
    // 内容不够一屏 → 不能滚
    const few = VirtualList{ .id_base = 1, .count = 3, .style = .{ .row_h = 20, .view_h = 200 } };
    try std.testing.expectEqual(@as(f32, 0), few.maxScroll(1.0));
    try std.testing.expectEqual(@as(f32, 0), few.clamp(1.0, 999));
}

test "vlist：clamp 夹住负值与越界" {
    const vl = VirtualList{ .id_base = 1, .count = 100, .style = .{ .row_h = 20, .view_h = 200 } };
    try std.testing.expectEqual(@as(f32, 0), vl.clamp(1.0, -50));
    try std.testing.expectEqual(@as(f32, 1800), vl.clamp(1.0, 9999));
    try std.testing.expectEqual(@as(f32, 120), vl.by(1.0, 100, 20));
    try std.testing.expectEqual(@as(f32, 80), vl.by(1.0, 100, -20));
}

test "vlist.range：按 scroll 切可见区，上下各带 overscan" {
    const vl = VirtualList{ .id_base = 1, .count = 100, .style = .{ .row_h = 20, .view_h = 200, .overscan = 2 } };
    // 顶部：10 行可见 + 1 行兜底 + 2 行 overscan
    const r0 = vl.range(1.0);
    try std.testing.expectEqual(@as(usize, 0), r0.first);
    try std.testing.expectEqual(@as(usize, 13), r0.last);
    // 滚到第 50 行顶
    const vl50 = VirtualList{ .id_base = 1, .count = 100, .scroll = 1000, .style = .{ .row_h = 20, .view_h = 200, .overscan = 2 } };
    const r1 = vl50.range(1.0);
    try std.testing.expectEqual(@as(usize, 48), r1.first);
    try std.testing.expectEqual(@as(usize, 63), r1.last);
    // 到底：last 不超过 count
    const vb = VirtualList{ .id_base = 1, .count = 100, .scroll = 99999, .style = .{ .row_h = 20, .view_h = 200, .overscan = 2 } };
    const r2 = vb.range(1.0);
    try std.testing.expectEqual(@as(usize, 100), r2.last);
    try std.testing.expect(r2.first < r2.last);
}

test "vlist.range：空列表与不虚拟化" {
    const empty = VirtualList{ .id_base = 1, .count = 0, .style = .{ .row_h = 20, .view_h = 200 } };
    const e = empty.range(1.0);
    try std.testing.expectEqual(@as(usize, 0), e.first);
    try std.testing.expectEqual(@as(usize, 0), e.last);

    const all = VirtualList{ .id_base = 1, .count = 42, .style = .{ .row_h = 20, .view_h = 0 } };
    const a = all.range(1.0);
    try std.testing.expectEqual(@as(usize, 0), a.first);
    try std.testing.expectEqual(@as(usize, 42), a.last);
}

test "vlist.reveal：只在越界时滚，且夹住边界" {
    const vl = VirtualList{ .id_base = 1, .count = 100, .style = .{ .row_h = 20, .view_h = 200 } };
    // 已可见不动
    try std.testing.expectEqual(@as(f32, 0), vl.reveal(1.0, 0, 3));
    // 在下方：滚到贴底（第 15 行底 320 - 视口 200 = 120）
    try std.testing.expectEqual(@as(f32, 120), vl.reveal(1.0, 0, 15));
    // 在上方：滚到贴顶
    try std.testing.expectEqual(@as(f32, 100), vl.reveal(1.0, 300, 5));
    // 最后一行不会滚过 maxScroll
    const last = vl.reveal(1.0, 0, 99);
    try std.testing.expectEqual(vl.maxScroll(1.0), last);
}

test "vlist：view_h 是 DIP，reveal 按 s 换算" {
    // 上一批踩过的坑：view_h 传的是 DIP，内部再乘 s。这条把换算关系钉住。
    const vl = VirtualList{ .id_base = 1, .count = 100, .style = .{ .row_h = 34, .view_h = 34 * 16 } };
    try std.testing.expectEqual(@as(f32, 34 * 16 * 1.25), vl.viewH(1.25));
    // 缩放 1.25 时第 15 行刚好整行可见，不该滚
    try std.testing.expectEqual(@as(f32, 0), vl.reveal(1.25, 0, 15));
    // 第 16 行整行在视口外 → 滚一行（34 × 1.25 = 42.5）
    try std.testing.expectEqual(@as(f32, 42.5), vl.reveal(1.25, 0, 16));
}

test "vlist.indexAt：id 反查行号，越界返 null" {
    const vl = VirtualList{ .id_base = 5000, .count = 10 };
    try std.testing.expectEqual(@as(?usize, 0), vl.indexAt(5000));
    try std.testing.expectEqual(@as(?usize, 9), vl.indexAt(5009));
    try std.testing.expectEqual(@as(?usize, null), vl.indexAt(4999));
    try std.testing.expectEqual(@as(?usize, null), vl.indexAt(5010));
}

/// 五行不定高：40 / 40 / 400 / 40 / 40，前缀和手算好钉在这
const demo_offsets = [_]f32{ 0, 40, 80, 480, 520, 560 };

test "vlist.offsets：内容高、可见区间、reveal 全按前缀和走" {
    const vl = VirtualList{
        .id_base = 1,
        .count = 5,
        .offsets = &demo_offsets,
        .style = .{ .row_h = 32, .view_h = 200, .overscan = 0 },
    };
    // 总高取前缀和末项，不是 count × row_h
    try std.testing.expectEqual(@as(f32, 560), vl.contentH(1.0));
    try std.testing.expectEqual(@as(f32, 360), vl.maxScroll(1.0));

    // 顶部：0-40 / 40-80 / 80-480 覆盖前 200 像素
    const r0 = vl.range(1.0);
    try std.testing.expectEqual(@as(usize, 0), r0.first);
    try std.testing.expectEqual(@as(usize, 3), r0.last);

    // 滚到 300：落在第 2 行（80-480）内部，视口 300-500 还吃到第 3 行（480-520）
    const vl300 = VirtualList{
        .id_base = 1,
        .count = 5,
        .offsets = &demo_offsets,
        .scroll = 300,
        .style = .{ .view_h = 200, .overscan = 0 },
    };
    const r1 = vl300.range(1.0);
    try std.testing.expectEqual(@as(usize, 2), r1.first);
    try std.testing.expectEqual(@as(usize, 4), r1.last);

    // 滚到底（超过 maxScroll 会被夹）：最后三行
    const vb = VirtualList{
        .id_base = 1,
        .count = 5,
        .offsets = &demo_offsets,
        .scroll = 99999,
        .style = .{ .view_h = 200, .overscan = 0 },
    };
    const r2 = vb.range(1.0);
    try std.testing.expectEqual(@as(usize, 2), r2.first);
    try std.testing.expectEqual(@as(usize, 5), r2.last);

    // reveal：越下界贴底（520 - 200 = 320），界内不动，越上界贴顶
    try std.testing.expectEqual(@as(f32, 320), vl.reveal(1.0, 0, 3));
    try std.testing.expectEqual(@as(f32, 0), vl.reveal(1.0, 0, 1));
    try std.testing.expectEqual(@as(f32, 0), vl.reveal(1.0, 360, 0));
}

test "vlist.offsets：长度对不上时退回定高全建，不越界" {
    const bad = [_]f32{ 0, 40 }; // 应该 6 个，只给了 2 个
    const vl = VirtualList{
        .id_base = 1,
        .count = 5,
        .offsets = &bad,
        .style = .{ .row_h = 20, .view_h = 200 },
    };
    try std.testing.expectEqual(@as(f32, 100), vl.contentH(1.0));
    const r = vl.range(1.0);
    try std.testing.expectEqual(@as(usize, 0), r.first);
    try std.testing.expectEqual(@as(usize, 5), r.last);
}

test "vlist.offsets：高 DPI 下前缀和按 DIP 存、乘 s 得像素" {
    // 1.25 缩放：560 DIP → 700 像素；视口 200 DIP → 250 像素
    const vl = VirtualList{
        .id_base = 1,
        .count = 5,
        .offsets = &demo_offsets,
        .style = .{ .view_h = 200, .overscan = 0 },
    };
    try std.testing.expectEqual(@as(f32, 700), vl.contentH(1.25));
    try std.testing.expectEqual(@as(f32, 450), vl.maxScroll(1.25));
    // 镜头在 400 DIP = 500 像素：落在第 2 行（80-480 DIP）里
    const vl400 = VirtualList{
        .id_base = 1,
        .count = 5,
        .offsets = &demo_offsets,
        .scroll = 500, // 像素
        .style = .{ .view_h = 200, .overscan = 0 },
    };
    const r = vl400.range(1.25);
    try std.testing.expectEqual(@as(usize, 2), r.first);
}
