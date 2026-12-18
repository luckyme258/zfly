//! 多行输入框（TextArea）：软换行 + 选区 + 光标 + IME 合成串 + 占位符。
//!
//! 从 demo 的 `App.buildEditMultiline` 抽出来的。原来那段有 120 行，混着三件事：
//! ① 量字（`MeasureCtx` + `measureThunk`）② 可见行窗口（光标所在行必须露出来）
//! ③ 逐行切段建节点（普通字 / 选区块 / 光标 / 合成串 / 占位）。这里把三件都收进控件，
//! 调用方只剩：给 `Editor`、给内容宽、给焦点态，然后 `draw()`。
//!
//! 与单行 `TextField` 的分工一致：控件不持状态（文本与光标在调用方的 `Editor` 里），
//! 不吞事件；键盘、IME、焦点仍归 App。`draw` 回一个 `Result`，因为调用方还要拿
//! `start_row` / `line_h` 去换算「鼠标点在哪一行」「IME 候选窗贴哪」。

const std = @import("std");
const scene = @import("../scene/scene.zig");
const layout = @import("../layout/layout.zig");
const text_mod = @import("../dwrite_text/text.zig");
const text_edit = @import("../text_edit.zig");

const Node = scene.Node;

/// `Editor.Metrics` 要一个 `?*anyopaque` 的上下文 + C 式回调，
/// 把「哪套字 + 多大 + 多粗」打包进去，回调里再还原。
pub const MeasureCtx = struct { t: *text_mod.Text, size: f32, weight: u16 };

fn measureThunk(ctx: ?*anyopaque, bytes: []const u8) f32 {
    const c: *MeasureCtx = @ptrCast(@alignCast(ctx.?));
    return c.t.measure(bytes, c.size, c.weight);
}

pub const Style = struct {
    bg: [4]f32 = .{ 0.085, 0.095, 0.12, 1 },
    bg_focus: [4]f32 = .{ 0.105, 0.125, 0.17, 1 },
    edge: ?[4]f32 = .{ 0.22, 0.25, 0.32, 1 },
    edge_focus: ?[4]f32 = .{ 0.35, 0.62, 1, 1 },
    edge_w: f32 = 1,
    radius: f32 = 8,
    pad_x: f32 = 12,
    pad_y: f32 = 4,
    font_size: f32 = 14,
    weight: u16 = 400,
    fg: [4]f32 = .{ 0.92, 0.93, 0.95, 1 },
    placeholder_color: [4]f32 = .{ 0.45, 0.47, 0.52, 1 },
    sel_bg: [4]f32 = .{ 0.24, 0.42, 0.72, 0.55 },
    caret: [4]f32 = .{ 0.35, 0.62, 1, 1 },
    caret_w: f32 = 1.5,
    caret_h: f32 = 18,
};

pub const Result = struct {
    node: *Node,
    /// 可见窗口第一行的行号（点击定位、IME 定位都要它）
    start_row: usize,
    shown: usize,
    line_h: f32,
};

pub const TextArea = struct {
    id: u32,
    editor: *const text_edit.Editor,
    text: *text_mod.Text,
    style: Style = .{},
    placeholder: []const u8 = "",
    focused: bool = false,
    /// 光标这一帧露不露（闪烁由调用方的定时器决定；不在控件里做）
    caret_visible: bool = true,
    ime: []const u8 = "",
    /// 内容宽（调用方算：框宽 - 左右内边距；量字要用）
    avail_w: f32 = 200,
    /// 最多露几行（超了按光标所在行滚窗口）
    max_rows: usize = 8,
    /// 最小高度（内容很少时框也别塌）
    min_h: f32 = 30,
    /// 段节点的 key 基数（0 = 不挂 key；挂 key 是为了 diff 稳定）
    key_base: u32 = 0,

    pub fn draw(self: TextArea, sc: *scene.Scene, parent: ?*Node, s: f32) !Result {
        const st = self.style;
        const esize = st.font_size * s;
        const lh: f32 = @floatFromInt(self.text.lineHeightI(st.weight, esize));
        const pad_x = st.pad_x * s;
        const avail_w = @max(8 * s, self.avail_w);

        var mctx = MeasureCtx{ .t = self.text, .size = esize, .weight = st.weight };
        const mx = text_edit.Editor.Metrics{ .ctx = &mctx, .measure = measureThunk, .line_height = lh };

        const etxt = self.editor.text();
        const total_rows = self.editor.visualLineCount(avail_w, mx);
        const caret = self.editor.visualCaret(avail_w, mx);

        // 可见窗口：光标行必须露出来（等价于"滚到光标"）
        var start_row: usize = 0;
        if (total_rows > self.max_rows) {
            const want: usize = if (caret.index + 1 > self.max_rows) caret.index + 1 - self.max_rows else 0;
            start_row = @min(want, total_rows - self.max_rows);
        }
        const shown = @min(total_rows - start_row, self.max_rows);

        const box_h = @max(self.min_h * s, @as(f32, @floatFromInt(shown)) * lh + 8 * s);
        const box = try sc.box(parent, .{
            .axis = .column,
            .height = box_h,
            .cross_align = .start,
            .pad = .{ pad_x, st.pad_y * s, pad_x, st.pad_y * s },
            .gap = 0,
        }, if (self.focused) st.bg_focus else st.bg, st.radius * s);
        box.hit_id = self.id;
        box.tabbable = true;
        // 第二十二批：无障碍语义 0x2A = ROLE_SYSTEM_TEXT（读屏报"文本"、能读当前值）；
        // 主界面那个多行输入框走的是本控件，不是 TextField。
        box.role = 0x0000002A;
        box.clips = true; // 软换行之后理论上不超宽，兜底裁掉
        if (self.focused) {
            if (st.edge_focus) |e| _ = box.outline(st.edge_w * s, e);
        } else if (st.edge) |e| {
            _ = box.outline(st.edge_w * s, e);
        }

        const sel = self.editor.selection();
        const caret_col = if (self.focused and self.caret_visible) st.caret else [4]f32{ 0, 0, 0, 0 };
        const comp = if (self.focused) self.ime else &[_]u8{};
        const comp_w: f32 = if (comp.len > 0) self.text.measure(comp, esize, st.weight) else 0;

        var it = self.editor.visualIter(avail_w, mx);
        while (it.next()) |v| {
            if (v.index < start_row) continue;
            if (v.index >= start_row + shown) break;

            const lrow = try sc.box(box, .{
                .axis = .row,
                .width = avail_w,
                .height = lh,
                .gap = 0,
                .cross_align = .center,
            }, .{ 0, 0, 0, 0 }, 0);
            if (self.key_base != 0) _ = lrow.keyed(self.key_base + @as(u32, @intCast(v.index)));

            const caret_line = v.index == caret.index;
            var pos = v.start;
            while (true) {
                if (caret_line and pos == self.editor.cursor and pos <= v.end) {
                    if (comp.len > 0) {
                        const ccol = try sc.box(lrow, .{
                            .axis = .column,
                            .width = comp_w,
                            .height = lh,
                            .gap = 0,
                            .cross_align = .start,
                        }, .{ 0, 0, 0, 0 }, 0);
                        if (self.key_base != 0) _ = ccol.keyed(self.key_base + 10000);
                        _ = try sc.label(ccol, .{ .width = comp_w }, comp, esize, st.fg, st.weight, false);
                        _ = try sc.box(ccol, .{ .width = comp_w, .height = @max(1, s) }, st.caret, 0);
                    }
                    _ = try sc.box(lrow, .{ .width = @max(1, st.caret_w * s), .height = st.caret_h * s }, caret_col, 0);
                }
                if (pos >= v.end) break;

                // 段终点取"下一个样式边界"：选区起 / 选区止 / 光标 / 行尾
                var stop = v.end;
                if (sel) |r| {
                    if (r.lo > pos) stop = @min(stop, r.lo);
                    if (r.hi > pos) stop = @min(stop, r.hi);
                }
                if (self.editor.cursor > pos and self.editor.cursor < v.end) stop = @min(stop, self.editor.cursor);
                const nxt = @max(stop, text_edit.nextIndex(etxt, pos));
                const chunk = etxt[pos..nxt];
                const in_sel = if (sel) |r| pos >= r.lo and nxt <= r.hi else false;
                if (in_sel) {
                    const cw = self.text.measure(chunk, esize, st.weight);
                    const sbg = try sc.box(lrow, .{
                        .axis = .row,
                        .width = cw,
                        .height = lh - 4 * s,
                        .cross_align = .center,
                    }, st.sel_bg, 2 * s);
                    _ = try sc.label(sbg, .{ .width = cw }, chunk, esize, st.fg, st.weight, false);
                } else {
                    _ = try sc.label(lrow, .{}, chunk, esize, st.fg, st.weight, false);
                }
                pos = nxt;
            }

            // 占位符必须排在光标之后：row 的 x 按加入顺序累加，放前面会把光标顶到文字后面。
            // 也不与合成串同屏：删空后正在拼字时，占位和拼音会叠在一起。
            if (etxt.len == 0 and v.index == 0 and self.ime.len == 0) {
                _ = try sc.label(lrow, .{}, self.placeholder, esize, st.placeholder_color, st.weight, false);
            }
        }

        return .{ .node = box, .start_row = start_row, .shown = shown, .line_h = lh };
    }
};

/// 给调用方算 `avail_w` 用：框宽 - 左右内边距（量字和视觉行都按它折行）
pub fn availWidth(box_w: f32, s: f32, st: Style) f32 {
    return @max(8 * s, box_w - st.pad_x * 2 * s);
}

test "textarea.availWidth：扣掉左右内边距，且给个下限" {
    const st = Style{ .pad_x = 12 };
    try std.testing.expectEqual(@as(f32, 376), availWidth(400, 1.0, st));
    // 框比内边距还窄：不返回负数
    try std.testing.expectEqual(@as(f32, 8), availWidth(10, 1.0, st));
    // 缩放作用在内边距上
    try std.testing.expectEqual(@as(f32, 352), availWidth(400, 2.0, st));
}

test "textarea.draw 能被引用（编译期过一遍函数体）" {
    _ = TextArea.draw;
    _ = measureThunk;
}
