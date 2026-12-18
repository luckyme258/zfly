//! 单行输入框（TextField）：框 + 文本 + 选区底色 + 光标竖条 + 占位符 + IME 合成串。
//!
//! 这里**只管画**：文本与光标是调用方持有的 `text_edit.Editor`（纯逻辑内核，已在框架里），
//! 键盘、IME、焦点都归 App；控件不持状态、不吞事件，点击只发 `hit_id`。
//!
//! 横向滚动不搬 `scroll_x`（scene 没有水平偏移通道）：整字符跳前缀，
//! 和系统输入框手感一致，也不会切半个字。`skipPx` 是纯函数，能单独测。

const std = @import("std");
const scene = @import("../scene/scene.zig");
const layout = @import("../layout/layout.zig");
const text_edit = @import("../text_edit.zig");

const Node = scene.Node;

pub const Style = struct {
    bg: [4]f32 = .{ 0.10, 0.11, 0.13, 1 },
    bg_focus: [4]f32 = .{ 0.12, 0.13, 0.16, 1 },
    edge: ?[4]f32 = .{ 0.22, 0.24, 0.28, 1 },
    edge_focus: ?[4]f32 = .{ 0.35, 0.62, 1, 1 },
    edge_w: f32 = 1,
    radius: f32 = 7,
    pad_x: f32 = 10,
    height: f32 = 30,
    font_size: f32 = 13,
    weight: u16 = 400,
    fg: [4]f32 = .{ 0.92, 0.93, 0.95, 1 },
    /// 占位符与"空框"的字色
    placeholder: [4]f32 = .{ 0.45, 0.47, 0.52, 1 },
    caret: [4]f32 = .{ 0.35, 0.62, 1, 1 },
    caret_w: f32 = 1.5,
    /// 选区底色（画在字下面）
    sel_bg: [4]f32 = .{ 0.24, 0.42, 0.72, 0.55 },
};

pub const TextField = struct {
    id: u32,
    /// 调用方持有的编辑内核（帧间存活）
    editor: *const text_edit.Editor,
    style: Style = .{},
    placeholder: []const u8 = "",
    focused: bool = false,
    /// IME 还没定稿的串（只在聚焦时画，不进 Editor）
    ime: []const u8 = "",
    /// 上一帧量到的内容可用宽（<=0 = 不滚动，整行都画）
    avail_w: f32 = 0,
    /// 固定宽（null = 跟着父容器拉伸）
    width: ?f32 = null,

    pub fn draw(self: TextField, sc: *scene.Scene, parent: ?*Node, s: f32) !*Node {
        const st = self.style;
        const t = sc.text;
        const fs = st.font_size * s;
        const box = try sc.box(parent, .{
            .axis = .row,
            .width = if (self.width) |w| w * s else null,
            .height = st.height * s,
            .pad = .{ st.pad_x * s, 0, st.pad_x * s, 0 },
            .gap = 0,
            .cross_align = .center,
        }, if (self.focused) st.bg_focus else st.bg, st.radius * s);
        box.hit_id = self.id;
        box.tabbable = true;
        // 无障碍语义：0x2A = ROLE_SYSTEM_TEXT（读屏报"文本"、允许直接输入）
        box.role = 0x0000002A;
        box.clips = true; // 超宽文本不许溢出到框外
        if (self.focused) {
            if (st.edge_focus) |e| _ = box.outline(st.edge_w * s, e);
        } else if (st.edge) |e| {
            _ = box.outline(st.edge_w * s, e);
        }

        const etxt = self.editor.text();
        const ime = if (self.focused) self.ime else &[_]u8{};
        const ime_w: f32 = if (ime.len > 0) t.measure(ime, fs, st.weight) else 0;

        if (etxt.len == 0 and ime.len == 0) {
            if (self.placeholder.len > 0) {
                _ = try sc.label(box, .{}, self.placeholder, fs, st.placeholder, st.weight, false);
            }
            if (self.focused) try caretBar(sc, box, s, st, fs);
            return box;
        }

        const cur = self.editor.cursor;
        const prefix = t.measure(etxt[0..cur], fs, st.weight);
        const skip = skipPx(prefix, prefix + ime_w, self.avail_w);
        var start: usize = 0;
        if (skip > 0) {
            var acc: f32 = 0;
            while (start < etxt.len) {
                const n = text_edit.nextIndex(etxt, start);
                const w = t.measure(etxt[start..n], fs, st.weight);
                if (acc + w > skip) break;
                acc += w;
                start = n;
            }
        }

        // 三段：光标前的普通字 / 选区（底色 + 字）/ 光标后的普通字。选区落在 [lo,hi) 字节上。
        const sel = self.editor.selection();
        if (sel) |r| {
            const a = @max(r.lo, start);
            if (a > start) _ = try sc.label(box, .{}, etxt[start..a], fs, st.fg, st.weight, false);
            if (r.hi > a) {
                const mark = try sc.box(box, .{ .axis = .row, .cross_align = .center }, st.sel_bg, 0);
                _ = try sc.label(mark, .{}, etxt[a..r.hi], fs, st.fg, st.weight, false);
            }
            if (etxt.len > r.hi) _ = try sc.label(box, .{}, etxt[r.hi..], fs, st.fg, st.weight, false);
        } else {
            if (cur > start) _ = try sc.label(box, .{}, etxt[start..cur], fs, st.fg, st.weight, false);
            if (etxt.len > cur) _ = try sc.label(box, .{}, etxt[cur..], fs, st.fg, st.weight, false);
        }

        // IME 合成串挂在光标处（带下划线感：用 caret 色的细底线太贵，先用 caret 色字）
        if (ime.len > 0) {
            _ = try sc.label(box, .{}, ime, fs, st.caret, st.weight, false);
        }
        if (self.focused) try caretBar(sc, box, s, st, fs);
        return box;
    }
};

fn caretBar(sc: *scene.Scene, parent: *Node, s: f32, st: Style, fs: f32) !void {
    const lh: f32 = @floatFromInt(sc.text.lineHeightI(st.weight, fs));
    _ = try sc.box(parent, .{
        .width = st.caret_w * s,
        .height = @max(8 * s, lh - 6 * s),
    }, st.caret, 0);
}

/// 纯函数：光标要留在框里，前缀该跳过多少像素。
/// `avail <= 0` 表示这帧还没量到宽（布局未跑），一律不滚——宁可不滚，也不要瞎跳。
pub fn skipPx(prefix_w: f32, caret_end_w: f32, avail: f32) f32 {
    if (avail <= 0) return 0;
    const by_caret = prefix_w - avail;
    const by_ime = caret_end_w - avail;
    return @max(@max(0, by_caret), by_ime);
}

test "textfield.skipPx：不溢出为 0，溢出按光标/合成串取较大者" {
    try std.testing.expectEqual(@as(f32, 0), skipPx(50, 50, 100));
    // 光标在 130、框只有 100：跳 30，让光标贴右边
    try std.testing.expectEqual(@as(f32, 30), skipPx(130, 130, 100));
    // 合成串比光标更靠右：按合成串末端算，否则拼音会被顶出框
    try std.testing.expectEqual(@as(f32, 55), skipPx(120, 155, 100));
    // 没量到宽（0）时不滚
    try std.testing.expectEqual(@as(f32, 0), skipPx(500, 500, 0));
}

test "textfield.draw 能被引用（编译期过一遍函数体）" {
    _ = TextField.draw;
    _ = caretBar;
}
