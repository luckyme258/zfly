//! 二维码编码（薄封装：C 版 qrcodegen → Zig 的 `Code` 位图）。
//!
//! 分工：编码/纠错/掩码全交给上游 `src/third_party/qrcodegen.c`（Nayuki, MIT），
//! 这里只做三件事——把文本转成 NUL 结尾、把结果摊平成 `size*size` 的 0/1 位图、
//! 提供 `isDark(x, y)` 给渲染层按模块画方块。
//!
//! 为什么不直接渲染成 RGBA 图片：二维码在界面上是「N 个方块」，交给自己的 quad
//! 批渲染能跟着 DPI 缩放走，比先转成位图再缩放清楚。

const std = @import("std");
const c = @import("qrgen");

/// QR 最大版本 40 → 177 × 177 模块
pub const max_modules: usize = 177;

pub const Ecc = enum(u8) {
    low = 0,
    medium = 1,
    quartile = 2,
    high = 3,
};

pub const Error = error{ TooLong, OutOfMemory };

pub const Code = struct {
    /// 边长（模块数），合法值形如 21, 25, ..., 177
    size: u16,
    /// `size * size` 个字节，非 0 = 黑
    buf: []u8,

    pub fn isDark(self: Code, x: u16, y: u16) bool {
        if (x >= self.size or y >= self.size) return false;
        return self.buf[@as(usize, y) * self.size + x] != 0;
    }

    pub fn deinit(self: Code, alloc: std.mem.Allocator) void {
        alloc.free(self.buf);
    }
};

/// `text` 可以是任意 UTF-8（B 站的二维码内容是 ASCII 的 URL，但别假设）。
/// 纠错档默认 M（约 15%），二维码在屏幕上被手指/反光挡一角也能扫出来。
pub fn encode(alloc: std.mem.Allocator, text: []const u8, ecl: Ecc) Error!Code {
    // 0.17 没有 dupeZ，用 allocSentinel 造一个 `[:0]u8`（C 要 NUL 结尾）
    const text_z = try alloc.allocSentinel(u8, text.len, 0);
    defer alloc.free(text_z);
    @memcpy(text_z[0..text.len], text);

    // 上游要求两块临时缓冲，长度都必须是 qrcodegen_BUFFER_LEN_MAX
    var tmp: [c.qrcodegen_BUFFER_LEN_MAX]u8 = undefined;
    var out: [c.qrcodegen_BUFFER_LEN_MAX]u8 = undefined;

    const ok = c.qrcodegen_encodeText(
        text_z.ptr,
        &tmp,
        &out,
        // translate-c 把这两个 enum 参数摊成了 c_uint / c_int，直接给整数
        @backingInt(ecl),
        1, // minVersion：1 起，让上游自己挑最短的
        40,
        @as(c_int, -1), // AUTO：8 种掩码里挑罚分最低的
        true, // boostEcl：不牺牲版本的前提下自动提升纠错档
    );
    if (!ok) return error.TooLong;

    const size: u16 = @intCast(c.qrcodegen_getSize(&out));
    const n: usize = @as(usize, size) * size;
    const buf = try alloc.alloc(u8, n);
    errdefer alloc.free(buf);

    var y: u16 = 0;
    while (y < size) : (y += 1) {
        var x: u16 = 0;
        while (x < size) : (x += 1) {
            buf[@as(usize, y) * size + x] = if (c.qrcodegen_getModule(&out, x, y)) 1 else 0;
        }
    }
    return .{ .size = size, .buf = buf };
}

// ---------- 单测 ----------

test "encode：尺寸符合 QR 版本公式，内容能落成位图" {
    const a = std.testing.allocator;
    const code = try encode(a, "https://example.com/qr-demo", .medium);
    defer code.deinit(a);

    // 版本 v 的边长是 17 + 4v（v=1 时 21），所以 (size-17) 必须能被 4 整除
    try std.testing.expect(code.size >= 21 and code.size <= max_modules);
    try std.testing.expectEqual(@as(u16, 0), (code.size - 17) % 4);
    try std.testing.expectEqual(@as(usize, code.size) * code.size, code.buf.len);

    // 黑模块必须真的存在（全白说明矩阵没拷对）
    var dark: usize = 0;
    for (code.buf) |b| {
        if (b != 0) dark += 1;
    }
    try std.testing.expect(dark > 0);
}

test "encode：三个角的 finder pattern 是 7x7 的黑框-白环-3x3 黑心" {
    const a = std.testing.allocator;
    const code = try encode(a, "hello", .low);
    defer code.deinit(a);

    const origins = [_][2]u16{
        .{ 0, 0 },
        .{ code.size - 7, 0 },
        .{ 0, code.size - 7 },
    };
    for (origins) |o| {
        // 外框四边全黑
        var i: u16 = 0;
        while (i < 7) : (i += 1) {
            try std.testing.expect(code.isDark(o[0] + i, o[1]));
            try std.testing.expect(code.isDark(o[0] + i, o[1] + 6));
            try std.testing.expect(code.isDark(o[0], o[1] + i));
            try std.testing.expect(code.isDark(o[0] + 6, o[1] + i));
        }
        // 第二圈是白环
        try std.testing.expect(!code.isDark(o[0] + 1, o[1] + 1));
        try std.testing.expect(!code.isDark(o[0] + 5, o[1] + 5));
        // 中心 3x3 全黑
        try std.testing.expect(code.isDark(o[0] + 3, o[1] + 3));
        try std.testing.expect(code.isDark(o[0] + 2, o[1] + 2));
        try std.testing.expect(code.isDark(o[0] + 4, o[1] + 4));
    }
}

test "encode：超长文本给 TooLong，不越界写" {
    const a = std.testing.allocator;
    var big = std.ArrayList(u8).empty;
    defer big.deinit(a);
    try big.appendNTimes(a, 'x', 3000); // 40 版 L 档也只到 ~2953 字节
    try std.testing.expectError(error.TooLong, encode(a, big.items, .low));
}

test "isDark：越界坐标安全返回 false" {
    const a = std.testing.allocator;
    const code = try encode(a, "x", .low);
    defer code.deinit(a);
    try std.testing.expect(!code.isDark(code.size, 0));
    try std.testing.expect(!code.isDark(0, code.size));
    try std.testing.expect(!code.isDark(65535, 65535));
}
