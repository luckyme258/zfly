//! 帧飞行记录器（写入侧）。
//!
//! 目的：把"强时序、难复现"的现场留成一条可比的证据链——一行一个 JSON 对象（JSONL），
//! 主线程侧只做格式化 + 一次 `write`，不做任何判断、不参与渲染决策。
//!
//! 默认关闭：只有 `ZFLY_RECORD=1` 且 `App.create` 拿到了 `std.Io` 才开。
//! 关闭时全部方法都是"先看 bool 再返回"，对帧耗时无可见影响。
//!
//! 行格式（字段只用基础类型，方便任何语言写小工具读）：
//!   {"k":"head",  "ver":"0.17.1","w":1100,"h":720,"scale":1,"cfg":"<hex16>"}
//!   {"k":"ev",    "f":3,"t":"click","id":900}
//!   {"k":"char",  "f":3,"c":97}
//!   {"k":"frame", "f":3,"full":false,"nodes":102,"changed":4,"rects":1,
//!    "x":388,"y":504,"w":286,"h":79,"px":22594,"quads":92,"cap":441,
//!    "batches":1,"build_us":1258,"pack_us":2178,"diff_us":66,"render_us":436,
//!    "sig":"<hex16>"}
//!
//! `sig` 是这一帧结构化摘要的 FNV-1a-64：同一台机器、同一输入、同一配置，两条记录的
//! 同号帧必须同 `sig`。它只覆盖字段，不覆盖像素——跨机器/DPI/驱动比 `sig` 才有意义，
//! 比像素 hash 没有意义（字体栅格会漂），这是这个信号的边界。

const std = @import("std");

pub const default_path = "_scratch/frame.jsonl";
pub const max_line = 512;

pub const Recorder = struct {
    file: ?std.Io.File = null,
    io: ?std.Io = null,
    on: bool = false,
    /// 已写行数，收尾打印一行 `[rec] ...` 方便脚本确认真的在记
    lines: u32 = 0,
    /// 整段记录的事件滚动指纹：两条记录同输入时它也必须相同
    roll: u64 = fnv_offset,

    pub const fnv_offset: u64 = 0xcbf29ce484222325;
    pub const fnv_prime: u64 = 0x100000001b3;

    /// 打开记录器。`ZFLY_RECORD=1` + 有 `std.Io` 才真的落盘。
    pub fn open(backing: std.mem.Allocator, io: ?std.Io) Recorder {
        _ = backing;
        var self = Recorder{};
        const i = io orelse return self;
        if (!envFlag("ZFLY_RECORD")) return self;
        var pbuf: [256]u8 = undefined;
        const path = envStr("ZFLY_RECORD_PATH", &pbuf) orelse default_path;
        if (std.mem.lastIndexOfScalar(u8, path, '/')) |cut| {
            std.Io.Dir.cwd().createDirPath(i, path[0..cut]) catch {};
        }
        self.file = std.Io.Dir.cwd().createFile(i, path, .{}) catch |e| {
            std.debug.print("[rec] 打不开 {s}: {t}（记录关闭）\n", .{ path, e });
            return self;
        };
        self.io = i;
        self.on = true;
        std.debug.print("[rec] 记录到 {s}\n", .{path});
        return self;
    }

    pub fn close(self: *Recorder) void {
        if (self.file) |f| {
            if (self.io) |i| f.close(i);
        }
        self.file = null;
        self.on = false;
    }

    /// 写一行（自动补换行）。关着的时候直接返回，连格式化都不做。
    pub fn line(self: *Recorder, comptime fmt: []const u8, args: anytype) void {
        const i = self.io orelse return;
        const f = self.file orelse return;
        var buf: [max_line]u8 = undefined;
        const body = std.fmt.bufPrint(&buf, fmt, args) catch return;
        var out: [max_line + 1]u8 = undefined;
        @memcpy(out[0..body.len], body);
        out[body.len] = '\n';
        f.writeStreamingAll(i, out[0 .. body.len + 1]) catch {
            self.close();
            return;
        };
        self.lines += 1;
        self.roll = fnvMix(self.roll, body);
    }
};

/// 结构化摘要 → 64 位指纹。纯函数，测试直接比字面量。
pub fn fnvMix(seed: u64, bytes: []const u8) u64 {
    var h = seed;
    for (bytes) |b| {
        h ^= b;
        h *%= Recorder.fnv_prime;
    }
    return h;
}

pub fn sigText(h: u64, buf: *[16]u8) []const u8 {
    const hex = "0123456789abcdef";
    var i: usize = 0;
    while (i < 16) : (i += 1) buf[i] = hex[(h >> @intCast((15 - i) * 4)) & 0xf];
    return buf[0..16];
}

fn envFlag(name: []const u8) bool {
    var wbuf: [64]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(wbuf[0..62], name) catch return false;
    wbuf[n] = 0;
    var vbuf: [16]u16 = undefined;
    const len = win.GetEnvironmentVariableW(@ptrCast(&wbuf[0]), &vbuf, vbuf.len);
    if (len == 0 or len >= vbuf.len) return false;
    return std.mem.eql(u16, vbuf[0..len], &.{'1'});
}

fn envStr(name: []const u8, out: *[256]u8) ?[]const u8 {
    var wbuf: [64]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(wbuf[0..62], name) catch return null;
    wbuf[n] = 0;
    var vbuf: [512]u16 = undefined;
    const len = win.GetEnvironmentVariableW(@ptrCast(&wbuf[0]), &vbuf, vbuf.len);
    if (len == 0 or len >= vbuf.len) return null;
    const ulen = std.unicode.utf16LeToUtf8(out, vbuf[0..len]) catch return null;
    return out[0..ulen];
}

const win = struct {
    extern "kernel32" fn GetEnvironmentVariableW(lpName: [*:0]const u16, lpBuffer: [*]u16, nSize: u32) callconv(.winapi) u32;
};

const testing = std.testing;

test "fnvMix 与 sigText 稳定" {
    const h = fnvMix(Recorder.fnv_offset, "abc");
    try testing.expectEqual(@as(u64, 0xe71fa2190541574b), h);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("e71fa2190541574b", sigText(h, &buf));
}

test "同一个种子吃不同字节会分叉" {
    try testing.expect(fnvMix(Recorder.fnv_offset, "frame#3") != fnvMix(Recorder.fnv_offset, "frame#4"));
}

test "关闭状态下 line 不写任何东西" {
    var r = Recorder{};
    r.line("{{\"k\":\"x\"}}", .{});
    try testing.expectEqual(@as(u32, 0), r.lines);
    try testing.expectEqual(Recorder.fnv_offset, r.roll);
}
