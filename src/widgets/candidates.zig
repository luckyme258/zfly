//! 候选条：自写输入法的候选列表控件（只画 + 报命中，选择状态由调用方持有）。
//!
//! 和 Checkbox 一个套路：不持状态、不吞事件，`id_base + i` 就是第 i 个候选的命中 id，
//! 点一下会以这个 id 走 `dispatchUp`。键盘选择（1–9 / 左右）归 App——它才知道
//! 组合串到哪一步了。
//!
//! 为什么不用系统的候选窗：`ImmSetCandidateWindow` 只能挪位置，微软拼音自己画的那个
//! 窗口里的字号、配色、行列都跟我们的主题无关；自写输入法（`ImmAssociateContext(hwnd, null)`）
//! 路径下干脆自己画，一条横排、带序号、选中项用强调色底。

const std = @import("std");
const scene = @import("../scene/scene.zig");
const Node = scene.Node;

pub const Style = struct {
    bg: [4]f32 = .{ 0.10, 0.12, 0.16, 1 },
    fg: [4]f32 = .{ 0.87, 0.90, 0.95, 1 },
    dim: [4]f32 = .{ 0.55, 0.60, 0.68, 1 },
    sel_bg: [4]f32 = .{ 0.35, 0.55, 0.95, 0.85 },
    sel_fg: [4]f32 = .{ 1, 1, 1, 1 },
    radius: f32 = 6,
    pad_x: f32 = 8,
    pad_y: f32 = 4,
    gap: f32 = 2,
    font_size: f32 = 13,
    index_size: f32 = 10.5,
};

pub const Bar = struct {
    /// 第 i 个候选的命中 id = id_base + i（0 = 不吃点击）
    id_base: u32 = 0,
    items: []const []const u8 = &.{},
    /// 当前高亮项（0 起）
    sel: usize = 0,
    /// 是否在候选前画 "1 " 这种序号（系统候选窗就是这么标的）
    numbered: bool = true,
    style: Style = .{},

    pub fn draw(self: Bar, sc: *scene.Scene, parent: ?*Node, s: f32) !*Node {
        const st = self.style;
        // 高度必须自己给：这一版 label 节点没有自撑高度，留 auto 会把整条压扁、
        // 候选和下面的正文叠在一起（真机第一版就是这个样子）。
        const line_h = st.font_size * 1.5 * s;
        const row_h = line_h + st.pad_y * 2 * s;
        // 坑 57：row 里的子 box 不会按内容自算宽（不给 width 就全叠在同一个 x 上）。
        // 所以每个候选的宽要先量字：序号宽 + 间距 + 候选字宽 + 两侧内边距。
        var total_w: f32 = st.pad_x * 2 * s;
        for (self.items, 0..) |txt, i| {
            total_w += self.cellWidth(sc, txt, i, s);
            if (i + 1 < self.items.len) total_w += st.gap * s;
        }
        const row = try sc.box(parent, .{
            .axis = .row,
            .width = total_w,
            .height = row_h,
            .gap = st.gap * s,
            .pad = .{ st.pad_x * s, st.pad_y * s, st.pad_x * s, st.pad_y * s },
            .cross_align = .center,
        }, st.bg, st.radius * s);

        for (self.items, 0..) |txt, i| {
            const on = i == self.sel;
            const cell = try sc.box(row, .{
                .axis = .row,
                .width = self.cellWidth(sc, txt, i, s),
                .height = line_h,
                .gap = 3 * s,
                .pad = .{ 6 * s, 0, 6 * s, 0 },
                .cross_align = .center,
            }, if (on) st.sel_bg else .{ 0, 0, 0, 0 }, (st.radius - 2) * s);
            if (self.id_base != 0) cell.hit_id = self.id_base + @as(u32, @intCast(i));

            const w: u16 = if (on) 600 else 400;
            if (self.numbered) {
                var ibuf: [8]u8 = undefined;
                const num = std.fmt.bufPrint(&ibuf, "{d}", .{i + 1}) catch "?";
                _ = try sc.label(cell, .{ .height = line_h }, num, st.index_size * s, if (on) st.sel_fg else st.dim, 600, false);
            }
            _ = try sc.label(cell, .{ .height = line_h }, txt, st.font_size * s, if (on) st.sel_fg else st.fg, w, false);
        }
        return row;
    }

    fn cellWidth(self: Bar, sc: *scene.Scene, txt: []const u8, i: usize, s: f32) f32 {
        const st = self.style;
        var w = sc.text.measure(txt, st.font_size * s, if (i == self.sel) 600 else 400);
        w += 12 * s; // 左右内边距
        if (self.numbered) {
            var ibuf: [8]u8 = undefined;
            const num = std.fmt.bufPrint(&ibuf, "{d}", .{i + 1}) catch "?";
            w += sc.text.measure(num, st.index_size * s, 600) + 3 * s;
        }
        return w;
    }
};

test "Bar.draw 能被引用" {
    _ = Bar.draw;
}
