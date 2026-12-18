//! 表格（Table）：一行表头 + 若干定列宽的数据行，支持悬停、选中、斑马纹。
//!
//! MyGo 的 `table.go` 有 30KB，大头是**列拖拽调宽、点击排序、虚拟化**——
//! 这三件都要跨帧状态与测量缓存。这里只搬"骨架"，也就是真正决定长相的部分：
//! - 列宽**显式给定**（不是内容自适应；zfly 的布局能直接表达定宽列）；
//! - 行高固定；表头高单独一个值；
//! - 悬停 / 选中各一套底色，选中行文字略微提亮；
//! - 斑马纹可选（`zebra`），只在非悬停非选中行上生效。
//!
//! 不做的（留给调用方或下一档）：列调宽、点击表头排序、虚拟化、单元格内嵌控件。

const std = @import("std");
const scene = @import("../scene/scene.zig");
const layout = @import("../layout/layout.zig");

const Node = scene.Node;

pub const Column = struct {
    title: []const u8,
    width: f32,
    /// 单元格对齐（表头跟同一列走）
    align_x: layout.Align = .start,
    /// 允许拖分隔线调宽（调用方把 `widths` 传进来才生效）
    resizable: bool = true,
};

pub const Row = struct {
    cells: []const []const u8,
};

/// 排序指示（纯展示：行序由调用方自己排好，这里只画那个小箭头）
pub const Sort = struct {
    col: usize,
    asc: bool,
};

/// 单元格自定义内容的回调：返回 true 表示这一格已经画好了（控件 / 图标 / 进度条都行），
/// 返回 false 就走默认的文字。参数里给了格子的内宽和缩放系数。
pub const CellFn = *const fn (
    ctx: ?*anyopaque,
    sc: *scene.Scene,
    parent: *Node,
    row_i: usize,
    col_i: usize,
    inner_w: f32,
    s: f32,
) anyerror!bool;

pub const Style = struct {
    header_h: f32 = 34,
    row_h: f32 = 32,
    pad_x: f32 = 10,
    font_size: f32 = 13,
    header_size: f32 = 12,
    weight: u16 = 400,
    header_weight: u16 = 600,
    header_bg: [4]f32 = .{ 0.20, 0.21, 0.24, 1 },
    header_fg: [4]f32 = .{ 0.62, 0.64, 0.70, 1 },
    fg: [4]f32 = .{ 0.88, 0.89, 0.92, 1 },
    fg_sel: [4]f32 = .{ 0.98, 0.98, 1.0, 1 },
    bg: [4]f32 = .{ 0, 0, 0, 0 },
    bg_hot: [4]f32 = .{ 0.20, 0.21, 0.24, 1 },
    bg_sel: [4]f32 = .{ 0.22, 0.35, 0.58, 1 },
    zebra: bool = true,
    bg_zebra: [4]f32 = .{ 1, 1, 1, 0.03 },
    radius: f32 = 8,
};

pub const Look = struct {
    header_h: f32,
    row_h: f32,
    pad_x: f32,
    font_size: f32,
    header_size: f32,
    clickable: bool,
};

/// 把文案截到 `max_w` 以内，末尾补 "…"。宽度够就原样返回（不分配）。
fn fit(sc: *scene.Scene, api: anytype, txt: []const u8, max_w: f32, size: f32, weight: u16) []const u8 {
    const t = api.text() orelse return txt;
    if (max_w <= 0) return "";
    if (t.measure(txt, size, weight) <= max_w) return txt;
    const ell_w = t.measure("…", size, weight);
    var end: usize = 0;
    var i: usize = 0;
    while (i < txt.len) {
        const n = std.unicode.utf8ByteSequenceLength(txt[i]) catch 1;
        const j = @min(txt.len, i + n);
        if (t.measure(txt[0..j], size, weight) + ell_w > max_w) break;
        end = j;
        i = j;
    }
    return std.fmt.allocPrint(sc.arena, "{s}…", .{txt[0..end]}) catch txt;
}

pub const Table = struct {
    /// 第 i 行的 id 是 `id_base + i`
    id_base: u32,
    cols: []const Column,
    rows: []const Row,
    selected: ?usize = null,
    style: Style = .{},
    /// 运行时列宽（拖拽调宽用；空 = 用 `cols[i].width`）。
    /// 长度必须和 `cols` 一致，调用方持有这份状态（控件本身不记跨帧数据）。
    widths: ?[]f32 = null,
    /// 表头每一格的命中 id = `header_id_base + i`（0 = 表头不吃点击）
    header_id_base: u32 = 0,
    /// 列分隔线的命中 id = `divider_id_base + i`（0 = 不画分隔线）
    divider_id_base: u32 = 0,
    /// 分隔线命中区的宽（DIP）
    divider_w: f32 = 8,
    /// 最小列宽（DIP），拖拽时夹住
    min_w: f32 = 44,
    /// 排序指示
    sort: ?Sort = null,
    /// 单元格自定义内容
    cell_fn: ?CellFn = null,
    cell_ctx: ?*anyopaque = null,

    pub fn resolve(self: Table, s: f32) Look {
        return .{
            .header_h = self.style.header_h * s,
            .row_h = self.style.row_h * s,
            .pad_x = self.style.pad_x * s,
            .font_size = self.style.font_size * s,
            .header_size = self.style.header_size * s,
            .clickable = true,
        };
    }

    /// 第 i 列当前的有效宽度（DIP）
    pub fn colW(self: Table, i: usize) f32 {
        if (self.widths) |ws| {
            if (i < ws.len) return ws[i];
        }
        return self.cols[i].width;
    }

    /// 表的总宽 = 各列宽之和（列宽不含左右 padding，padding 在单元格里）。
    pub fn width(self: Table, s: f32) f32 {
        var w: f32 = 0;
        for (0..self.cols.len) |i| w += self.colW(i) * s;
        return w;
    }

    /// 第 i 列右边界相对表左的 x（DIP 换算成设备像素）
    pub fn boundaryX(self: Table, i: usize, s: f32) f32 {
        var w: f32 = 0;
        for (0..i + 1) |k| w += self.colW(k);
        return w * s;
    }

    /// 鼠标 x（相对表左）落在哪条分隔线上（返回列下标，含第 0..n-1 条）。
    /// 命中区宽 = `divider_w * s`，为了好抓，取的是分隔线**中线两侧各一半**。
    pub fn dividerAt(self: Table, s: f32, x: f32) ?usize {
        const half = self.divider_w * s * 0.5;
        for (0..self.cols.len) |i| {
            if (!self.cols[i].resizable) continue;
            const bx = self.boundaryX(i, s);
            if (@abs(x - bx) <= half) return i;
        }
        return null;
    }

    /// 拖动分隔线 `i`：把它的右边界挪到 x（相对表左），返回新的列宽（已夹最小宽 / 上限）。
    pub fn resizeTo(self: Table, s: f32, i: usize, x: f32) f32 {
        var left: f32 = 0;
        for (0..i) |k| left += self.colW(k);
        const w = (x / s) - left;
        return std.math.clamp(w, self.min_w, 640);
    }

    /// 表的总高 = 表头 + 行数 × 行高。
    pub fn height(self: Table, s: f32) f32 {
        const lk = self.resolve(s);
        return lk.header_h + lk.row_h * @as(f32, @floatFromInt(self.rows.len));
    }

    /// 表内 y（相对表顶）→ 行下标。表头返回 null，越界返回 null。
    pub fn rowAt(self: Table, s: f32, y: f32) ?usize {
        const lk = self.resolve(s);
        if (y < lk.header_h) return null;
        const i = @as(usize, @intFromFloat(@floor((y - lk.header_h) / lk.row_h)));
        return if (i < self.rows.len) i else null;
    }

    pub fn draw(self: Table, sc: *scene.Scene, parent: ?*Node, api: anytype, s: f32) !*Node {
        const st = self.style;
        const lk = self.resolve(s);
        const hov = api.hover();

        const table = try sc.box(parent, .{
            .axis = .column,
            .width = self.width(s),
        }, st.bg, st.radius);

        // 表头
        const head = try sc.box(table, .{
            .axis = .row,
            .height = lk.header_h,
            .cross_align = .center,
        }, st.header_bg, 0);
        for (self.cols, 0..) |c, ci| {
            // 表头一格 = 标题（吃掉剩余宽）+ 右侧分隔线（拖拽调宽用）
            const cell = try sc.box(head, .{
                .axis = .row,
                .width = self.colW(ci) * s,
                .cross_align = .center,
            }, .{ 0, 0, 0, 0 }, 0);
            if (self.header_id_base != 0) cell.hit_id = self.header_id_base + @as(u32, @intCast(ci));
            // 第二十二批：表头进 Tab 链（键盘就能排序，回车=点表头）；角色报"列头"，
            // 名字走节点文字（"名称"/"大小"…，带 ▲▼ 的排序列也会念出来）
            if (self.header_id_base != 0) {
                cell.tabbable = true;
                cell.role = 0x00000027; // ROLE_SYSTEM_COLUMNHEADER
            }

            var title_buf: [96]u8 = undefined;
            const arrow: []const u8 = if (self.sort) |sv| blk: {
                if (sv.col != ci) break :blk "";
                break :blk if (sv.asc) " ▲" else " ▼";
            } else "";
            const title = std.fmt.bufPrint(&title_buf, "{s}{s}", .{ c.title, arrow }) catch c.title;

            _ = try sc.label(cell, .{
                .grow = 1,
                .pad = .{ lk.pad_x, 0, lk.pad_x, 0 },
                .cross_align = c.align_x,
            }, title, lk.header_size, st.header_fg, st.header_weight, false);
            if (self.divider_id_base != 0 and c.resizable) {
                const dz = try sc.box(cell, .{
                    .width = self.divider_w * s,
                    .height = lk.header_h,
                }, .{ 0, 0, 0, 0 }, 0);
                dz.hit_id = self.divider_id_base + @as(u32, @intCast(ci));
            }
        }

        // 数据行
        for (self.rows, 0..) |r, i| {
            const id = self.id_base + @as(u32, @intCast(i));
            const hot = if (hov) |h| h == id else false;
            const sel = if (self.selected) |v| v == i else false;

            const bg = if (sel)
                st.bg_sel
            else if (hot)
                st.bg_hot
            else if (st.zebra and i % 2 == 1)
                st.bg_zebra
            else
                st.bg;

            const row = try sc.box(table, .{
                .axis = .row,
                .height = lk.row_h,
                .cross_align = .center,
            }, bg, 0);
            row.hit_id = id;
            // 第二十二批：行也是 Tab 停靠点（回车=点行=选中），角色"列表项"，
            // 选中行带 SELECTED 位，读屏能报"已选中"
            row.tabbable = true;
            row.role = 0x00000022; // ROLE_SYSTEM_LISTITEM
            if (sel) row.a11y_state |= 0x00000002; // STATE_SYSTEM_SELECTED

            const fg = if (sel) st.fg_sel else st.fg;
            for (self.cols, 0..) |c, ci| {
                const cw = self.colW(ci);
                const inner = cw * s - lk.pad_x * 2;
                // 每格一个容器：自定义内容画在里面；回调不接就退回文字
                const cellbox = try sc.box(row, .{
                    .axis = .row,
                    .width = cw * s,
                    .pad = .{ lk.pad_x, 0, lk.pad_x, 0 },
                    .cross_align = c.align_x,
                }, .{ 0, 0, 0, 0 }, 0);
                if (self.cell_fn) |f| {
                    if (try f(self.cell_ctx, sc, cellbox, i, ci, inner, s)) continue;
                }
                const txt = if (ci < r.cells.len) r.cells[ci] else "";
                // 定宽列里的长文案必须自己截断：`Node.clips` 只裁子树，
                // 裁不到节点自己的文字，所以按列宽量完再补省略号。
                const fitted = fit(sc, api, txt, inner, lk.font_size, st.weight);
                _ = try sc.label(cellbox, .{ .grow = 1 }, fitted, lk.font_size, fg, st.weight, false);
            }
        }
        return table;
    }
};

/// 同 `Table.resizeTo`，但只吃一份宽度数组（鼠标逐像素移动时，不想为了算一个数造一张表）。
pub fn resizeWidth(s: f32, widths: []const f32, i: usize, x: f32, min_w: f32) f32 {
    var left: f32 = 0;
    for (0..i) |k| {
        if (k < widths.len) left += widths[k];
    }
    const w = (x / s) - left;
    return std.math.clamp(w, min_w, 640);
}

test "table.width/height：列宽求和、表头 + 行高×行数" {
    const cols = [_]Column{ .{ .title = "a", .width = 100 }, .{ .title = "b", .width = 60 } };
    const rows = [_]Row{
        .{ .cells = &.{ "1", "2" } },
        .{ .cells = &.{ "3", "4" } },
    };
    const t = Table{ .id_base = 1, .cols = &cols, .rows = &rows };
    try std.testing.expectEqual(@as(f32, 160), t.width(1.0));
    try std.testing.expectEqual(@as(f32, 98), t.height(1.0)); // 34 + 32*2
    try std.testing.expectEqual(@as(f32, 320), t.width(2.0));
}

test "table.rowAt：表头返回 null，行区间按行高切" {
    const cols = [_]Column{.{ .title = "a", .width = 10 }};
    const rows = [_]Row{ .{ .cells = &.{"1"} }, .{ .cells = &.{"2"} }, .{ .cells = &.{"3"} } };
    const t = Table{ .id_base = 1, .cols = &cols, .rows = &rows };
    try std.testing.expectEqual(@as(?usize, null), t.rowAt(1.0, 10)); // 表头里
    try std.testing.expectEqual(@as(?usize, 0), t.rowAt(1.0, 34)); // 第一行顶
    try std.testing.expectEqual(@as(?usize, 0), t.rowAt(1.0, 65)); // 第一行底
    try std.testing.expectEqual(@as(?usize, 1), t.rowAt(1.0, 66)); // 第二行顶
    try std.testing.expectEqual(@as(?usize, 1), t.rowAt(1.0, 97)); // 第二行底
    try std.testing.expectEqual(@as(?usize, 2), t.rowAt(1.0, 98)); // 第三行顶
    try std.testing.expectEqual(@as(?usize, null), t.rowAt(1.0, 130)); // 越界（= 总高）
}

test "table.draw 能被引用" {
    _ = Table.draw;
}

test "table：运行时列宽覆盖、边界坐标、分隔线命中" {
    const cols = [_]Column{ .{ .title = "a", .width = 100 }, .{ .title = "b", .width = 60 }, .{ .title = "c", .width = 80 } };
    var ws = [_]f32{ 120, 40, 200 };
    const t = Table{ .id_base = 1, .cols = &cols, .rows = &.{}, .widths = &ws, .divider_w = 8 };

    try std.testing.expectEqual(@as(f32, 120), t.colW(0));
    try std.testing.expectEqual(@as(f32, 360), t.width(1.0));
    try std.testing.expectEqual(@as(f32, 120), t.boundaryX(0, 1.0));
    try std.testing.expectEqual(@as(f32, 160), t.boundaryX(1, 1.0));

    // 命中区 ±4
    try std.testing.expectEqual(@as(?usize, 0), t.dividerAt(1.0, 118));
    try std.testing.expectEqual(@as(?usize, 1), t.dividerAt(1.0, 162));
    try std.testing.expectEqual(@as(?usize, null), t.dividerAt(1.0, 140));

    // 拖动：把第 0 列右边界拖到 200 → 宽 200；拖到 10 → 夹到最小 44
    try std.testing.expectEqual(@as(f32, 200), t.resizeTo(1.0, 0, 200));
    try std.testing.expectEqual(@as(f32, 44), t.resizeTo(1.0, 0, 10));
    // 第 1 列左边界在 200 → 拖到 260 得 60
    ws[0] = 200;
    try std.testing.expectEqual(@as(f32, 60), t.resizeTo(1.0, 1, 260));
}
