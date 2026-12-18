//! 行内富文本（runs）的**纯排版器**：只算"哪一段字落在第几行、行内 x 是多少"，
//! 不认识 DirectWrite、不认识 D3D11、不产生 quad —— 量字与行高全靠注入的三个回调。
//!
//! 为什么单独一层：`dwrite_text/text.zig` 的 `drawText` 是"边画边折行"，
//! 里面还有"英文整词下移要回退已画 quad"那套状态机；富文本要按 run 换字重/字号/底色，
//! 回退会变成按 run 记账，越改越脆。所以富文本走另一条路：
//! **先整段算出行（这里）→ 再按 item 逐片段画（scene.walk）**，两条路互不干扰，
//! 老的 `drawText` 一行不动（不填 runs 的节点仍然走它）。
//!
//! 折行策略：按码点贪心（不做英文整词回退）。富文本里"一个词跨两个 run"是常态，
//! 整词回退要跨 run 撤已排的片段，复杂度和收益不成比例，所以不做。
const std = @import("std");

/// 单个 run 的样式。用"0 / alpha 0 = 沿用基础样式"表达"没指定"，
/// 这样 `Run{ .from, .to }` 也能合法地用（等于把一段划出来但不改样式）。
pub const Style = struct {
    /// 字重。0 = 沿用 base_weight
    weight: u16 = 0,
    /// 字号 px。0 = 沿用 base_size
    size: f32 = 0,
    /// 文字颜色。alpha 0 = 沿用基础颜色
    color: [4]f32 = .{ 0, 0, 0, 0 },
    /// 灰底（行盒内一块纯色矩形）。alpha 0 = 没有底色
    bg: [4]f32 = .{ 0, 0, 0, 0 },
    /// 下划线（基线下方 1px 一道）
    underline: bool = false,
};

/// 字节偏移区间 [from, to)。**按 from 升序、互不重叠**（调用方保证）。
pub const Run = struct { from: usize, to: usize, style: Style = .{} };

/// 量一段字节在该字号/字重下的宽度
pub const MeasureFn = *const fn (ctx: ?*anyopaque, bytes: []const u8, size: f32, weight: u16) f32;
/// 该字号/字重的 ascent（基线距行顶）
pub const AscentFn = *const fn (ctx: ?*anyopaque, size: f32, weight: u16) f32;
/// 该字号/字重的整数行高
pub const LineHeightFn = *const fn (ctx: ?*anyopaque, size: f32, weight: u16) i32;

/// 三个回调打成一包：它们必须来自同一个 Text 实例，分开传容易传错
pub const Meter = struct {
    ctx: ?*anyopaque = null,
    measure: MeasureFn,
    ascent: AscentFn,
    line_height: LineHeightFn,
};

pub const Spec = struct {
    text: []const u8,
    base_size: f32,
    base_weight: u16,
    runs: []const Run = &.{},
    /// 0 = 不折行（单行）
    max_w: f32 = 0,
};

/// 一个"同一样式 + 同一行"的最长片段。`from`/`to` 恒在码点边界上。
pub const Item = struct {
    line: usize,
    from: usize,
    to: usize,
    /// 相对行首的 x 与宽度
    x: f32,
    w: f32,
    /// 命中的 run 下标；== runs.len 表示基础样式
    run: usize,
};

pub const Layout = struct {
    items: []Item,
    /// 每行的行高（该行所有片段的最大值）与基线离行顶的距离
    line_h: []f32,
    line_ascent: []f32,
    lines: usize,
    width: f32,
    height: f32,
};

fn nextIndex(s: []const u8, i: usize) usize {
    if (i >= s.len) return s.len;
    const b = s[i];
    const len: usize = if (b < 0x80) 1 else if (b & 0xE0 == 0xC0) 2 else if (b & 0xF0 == 0xE0) 3 else if (b & 0xF8 == 0xF0) 4 else 1;
    const n = i + len;
    return if (n > s.len) s.len else n;
}

/// pos 落在哪个 run 上（不在任何 run 里 = 基础样式，返回 runs.len）
pub fn runAt(runs: []const Run, pos: usize) usize {
    for (runs, 0..) |r, k| {
        if (pos >= r.from and pos < r.to) return k;
    }
    return runs.len;
}

/// 该 run 实际生效的字号
pub fn effSize(spec: Spec, idx: usize) f32 {
    if (idx >= spec.runs.len) return spec.base_size;
    const st = spec.runs[idx].style;
    return if (st.size > 0) st.size else spec.base_size;
}

/// 该 run 实际生效的字重
pub fn effWeight(spec: Spec, idx: usize) u16 {
    if (idx >= spec.runs.len) return spec.base_weight;
    const st = spec.runs[idx].style;
    return if (st.weight > 0) st.weight else spec.base_weight;
}

const Builder = struct {
    arena: std.mem.Allocator,
    items: std.ArrayListUnmanaged(Item) = .empty,
    line_h: std.ArrayListUnmanaged(f32) = .empty,
    line_ascent: std.ArrayListUnmanaged(f32) = .empty,
    lines: usize = 0,
    x: f32 = 0,
    line_w: f32 = 0,
    width: f32 = 0,
    max_asc: f32 = 0,
    max_lh: f32 = 0,
    cur: ?Item = null,

    fn closeItem(self: *Builder) !void {
        if (self.cur) |it| try self.items.append(self.arena, it);
        self.cur = null;
    }

    /// 当前行是否已经放了东西（有 item 或 x 已推进）
    fn lineHasContent(self: *Builder) bool {
        return self.cur != null or self.x > 0;
    }

    fn commitLine(self: *Builder) !void {
        const a: f32 = if (self.max_asc > 0) self.max_asc else 1;
        const h: f32 = if (self.max_lh > 0) self.max_lh else a + 4;
        try self.line_h.append(self.arena, h);
        try self.line_ascent.append(self.arena, a);
        self.lines += 1;
        self.width = @max(self.width, self.line_w);
        self.max_asc = 0;
        self.max_lh = 0;
        self.line_w = 0;
        self.x = 0;
    }
};

pub fn layout(arena: std.mem.Allocator, spec: Spec, meter: Meter) !Layout {
    var b = Builder{ .arena = arena };

    var i: usize = 0;
    while (i < spec.text.len) {
        if (spec.text[i] == '\r') {
            i += 1;
            continue;
        }
        if (spec.text[i] == '\n') {
            try b.closeItem();
            try b.commitLine();
            i += 1;
            continue;
        }

        const r = runAt(spec.runs, i);
        const size = effSize(spec, r);
        const weight = effWeight(spec, r);
        const nxt = nextIndex(spec.text, i);
        const adv = meter.measure(meter.ctx, spec.text[i..nxt], size, weight);

        // 折行：放不下且本行已经放了东西（至少保证一个字能落地）
        if (spec.max_w > 0 and b.x > 0 and b.x + adv > spec.max_w) {
            try b.closeItem();
            try b.commitLine();
        }
        // 整 run 下移：当本码点处于某个 run 的起点，且该 run 整段宽度在可用宽度内放得下，
        // 但当前行剩余空间不足时，先把整个 run 推到下一行，避免 run 被行切断。
        if (spec.max_w > 0 and b.x > 0 and r < spec.runs.len and i == spec.runs[r].from) {
            const run_to = spec.runs[r].to;
            const run_size = effSize(spec, r);
            const run_weight = effWeight(spec, r);
            const run_w = meter.measure(meter.ctx, spec.text[i..run_to], run_size, run_weight);
            if (run_w <= spec.max_w and b.x + run_w > spec.max_w) {
                try b.closeItem();
                try b.commitLine();
            }
        }

        // 样式边界：run 变了就换片段；折行之后 to != i 也会自然开新片段
        if (b.cur) |c| {
            if (c.run != r or c.to != i) try b.closeItem();
        }

        if (b.cur == null) {
            b.cur = Item{ .line = b.lines, .from = i, .to = nxt, .x = b.x, .w = adv, .run = r };
        } else {
            b.cur.?.to = nxt;
            b.cur.?.w += adv;
        }

        b.x += adv;
        b.line_w = @max(b.line_w, b.x);
        b.max_asc = @max(b.max_asc, meter.ascent(meter.ctx, size, weight));
        const lh_f: f32 = @floatFromInt(meter.line_height(meter.ctx, size, weight));
        b.max_lh = @max(b.max_lh, lh_f);
        i = nxt;
    }

    // 收尾：最后一段 + 最后一行（空文本也给一条空行，调用方通常不画）
    try b.closeItem();
    try b.commitLine();

    var height: f32 = 0;
    for (b.line_h.items) |h| height += h;

    return .{
        .items = try b.items.toOwnedSlice(arena),
        .line_h = try b.line_h.toOwnedSlice(arena),
        .line_ascent = try b.line_ascent.toOwnedSlice(arena),
        .lines = b.lines,
        .width = b.width,
        .height = height,
    };
}

// ---- 单测（假度量器：每码点 10px，行高 20，ascent 14）----

fn fakeMeasure(ctx: ?*anyopaque, bytes: []const u8, size: f32, weight: u16) f32 {
    _ = ctx;
    _ = size;
    _ = weight;
    var n: usize = 0;
    for (bytes) |ch| {
        if (ch & 0xC0 != 0x80) n += 1;
    }
    return @as(f32, @floatFromInt(n)) * 10;
}

fn fakeAscent(ctx: ?*anyopaque, size: f32, weight: u16) f32 {
    _ = ctx;
    _ = weight;
    // 字号 14 → ascent 12；字号 20 → ascent 16（方便测"行高取最大"）
    return if (size >= 18) 16 else 12;
}

fn fakeLineHeight(ctx: ?*anyopaque, size: f32, weight: u16) i32 {
    _ = ctx;
    _ = weight;
    return if (size >= 18) 26 else 18;
}

const fake_meter = Meter{
    .measure = fakeMeasure,
    .ascent = fakeAscent,
    .line_height = fakeLineHeight,
};

test "无 runs：按码点贪心折行" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 10 个码点 = 100px，max_w = 35 → 每行 3 个
    const l = try layout(arena, .{ .text = "abcdefghij", .base_size = 14, .base_weight = 400, .max_w = 35 }, fake_meter);
    try std.testing.expectEqual(@as(usize, 4), l.lines);
    try std.testing.expectEqual(@as(usize, 4), l.items.len);
    try std.testing.expectEqual(@as(f32, 4 * 18), l.height);
    try std.testing.expectEqual(@as(f32, 30), l.width);
    // 每段长度 3 / 3 / 3 / 1
    try std.testing.expectEqual(@as(usize, 0), l.items[0].from);
    try std.testing.expectEqual(@as(usize, 3), l.items[0].to);
    try std.testing.expectEqual(@as(usize, 9), l.items[3].from);
    try std.testing.expectEqual(@as(usize, 10), l.items[3].to);
}

test "runs 边界把同一行切成多段" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // "abcdef"：b..d 是 run 0（加粗），其余基础
    const runs = [_]Run{.{ .from = 1, .to = 4, .style = .{ .weight = 700 } }};
    const l = try layout(arena, .{
        .text = "abcdef",
        .base_size = 14,
        .base_weight = 400,
        .runs = &runs,
        .max_w = 0,
    }, fake_meter);
    try std.testing.expectEqual(@as(usize, 1), l.lines);
    try std.testing.expectEqual(@as(usize, 3), l.items.len);
    // 段 0：a（基础，run == runs.len = 1），段 1：bcd（run 0），段 2：ef（基础）
    try std.testing.expectEqual(@as(usize, 0), l.items[1].run);
    try std.testing.expectEqual(@as(usize, 1), l.items[0].run);
    try std.testing.expectEqual(@as(f32, 10), l.items[1].x);
    try std.testing.expectEqual(@as(f32, 30), l.items[1].w);
}

test "run 跨行时被切成两段（行内样式重来）" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // "abcdefghij"，run 覆盖 2..8，max_w=35 → 折成 4 行
    const runs = [_]Run{.{ .from = 2, .to = 8, .style = .{ .color = .{ 0.3, 0.6, 1.0, 1 } } }};
    const l = try layout(arena, .{
        .text = "abcdefghij",
        .base_size = 14,
        .base_weight = 400,
        .runs = &runs,
        .max_w = 35,
    }, fake_meter);
    try std.testing.expectEqual(@as(usize, 4), l.lines);
    // 第 0 行：0..2 基础 + 2..3 run；第 1 行整段 run；第 2 行 6..8 run + 8..9 基础
    try std.testing.expectEqual(@as(usize, 2), l.items[0].to);
    try std.testing.expectEqual(@as(usize, 3), l.items[1].to);
    try std.testing.expectEqual(@as(usize, 0), l.items[1].run);
    var run_items: usize = 0;
    for (l.items) |it| {
        if (it.run == 0) run_items += 1;
    }
    try std.testing.expect(run_items >= 3); // 至少被行切了 3 段
}

test "同一行混字号：行高与基线取最大" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const runs = [_]Run{.{ .from = 0, .to = 3, .style = .{ .size = 20 } }};
    const l = try layout(arena, .{
        .text = "abcdef",
        .base_size = 14,
        .base_weight = 400,
        .runs = &runs,
        .max_w = 0,
    }, fake_meter);
    try std.testing.expectEqual(@as(usize, 1), l.lines);
    // 20px run 的行高 26 / ascent 16 压过 14px 的 18 / 12
    try std.testing.expectEqual(@as(f32, 26), l.line_h[0]);
    try std.testing.expectEqual(@as(f32, 16), l.line_ascent[0]);
}

test "换行符 \\n 与末尾无换行" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const l = try layout(arena, .{ .text = "ab\ncd", .base_size = 14, .base_weight = 400, .max_w = 0 }, fake_meter);
    try std.testing.expectEqual(@as(usize, 2), l.lines);
    try std.testing.expectEqual(@as(usize, 2), l.items.len);
    try std.testing.expectEqual(@as(usize, 0), l.items[0].line);
    try std.testing.expectEqual(@as(usize, 1), l.items[1].line);
    try std.testing.expectEqual(@as(usize, 3), l.items[1].from);

    // 末尾带 '\n'：多出空行（height 多一行）
    const l2 = try layout(arena, .{ .text = "ab\n", .base_size = 14, .base_weight = 400, .max_w = 0 }, fake_meter);
    try std.testing.expectEqual(@as(usize, 2), l2.lines);
}

test "后一 run 整段放得下时整体下移不被切断" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // "ab" 基础样式 + "cdef" run 0，每码点 10px。
    // max_w = 50：若按码点贪心，"ab" 后剩 30px 能放 3 个 run 字符，run 会被切断；
    // 整 run 下移后 "cdef"（40px）完整落在第 1 行。
    const runs = [_]Run{.{ .from = 2, .to = 6, .style = .{ .weight = 700 } }};
    const l = try layout(arena, .{
        .text = "abcdef",
        .base_size = 14,
        .base_weight = 400,
        .runs = &runs,
        .max_w = 50,
    }, fake_meter);

    try std.testing.expectEqual(@as(usize, 2), l.lines);
    // 第 0 行只有基础样式 "ab"
    try std.testing.expectEqual(@as(usize, 0), l.items[0].line);
    try std.testing.expectEqual(@as(usize, 0), l.items[0].from);
    try std.testing.expectEqual(@as(usize, 2), l.items[0].to);
    // run 完整落在第 1 行，且未被切断
    try std.testing.expectEqual(@as(usize, 1), l.items[1].line);
    try std.testing.expectEqual(@as(usize, 0), l.items[1].run);
    try std.testing.expectEqual(@as(usize, 2), l.items[1].from);
    try std.testing.expectEqual(@as(usize, 6), l.items[1].to);
    try std.testing.expectEqual(@as(f32, 40), l.items[1].w);
    var run_items: usize = 0;
    for (l.items) |it| {
        if (it.run == 0) run_items += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), run_items);
}
