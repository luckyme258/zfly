//! 目录枚举的最小 Win32 封装：`FindFirstFileW` / `FindNextFileW` / `FindClose`。
//!
//! 为什么不用 `std.fs`：Zig 0.17 的 fs 已经并进 `std.Io`，拿不到 Io 实例就没法开目录；
//! 这里只要"列一个目录"，直接吃 Win32 更省事——代价是要自己写 `WIN32_FIND_DATAW`，
//! 而它的字段偏移一旦算错（FILETIME 是 8 字节但按 4 对齐）就会读出垃圾。
//!
//! 结构按 MSDN 原样展开，**不用 8 字节成员**（FILETIME 拆成两个 u32），
//! 所以 `extern struct` 默认 4 对齐正好对上。
const std = @import("std");

pub const FILETIME = extern struct {
    low: u32 = 0,
    high: u32 = 0,
};

pub const WIN32_FIND_DATAW = extern struct {
    attributes: u32 = 0,
    creation: FILETIME = .{},
    last_access: FILETIME = .{},
    last_write: FILETIME = .{},
    size_high: u32 = 0,
    size_low: u32 = 0,
    reserved0: u32 = 0,
    reserved1: u32 = 0,
    name: [260]u16 = undefined,
    alt_name: [14]u16 = undefined,
};

pub const INVALID_HANDLE_VALUE: usize = ~@as(usize, 0);
pub const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;

extern "kernel32" fn FindFirstFileW(path: [*:0]const u16, data: *WIN32_FIND_DATAW) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn FindNextFileW(handle: *anyopaque, data: *WIN32_FIND_DATAW) callconv(.winapi) i32;
extern "kernel32" fn FindClose(handle: *anyopaque) callconv(.winapi) i32;

pub const Entry = struct {
    name: []const u8,
    is_dir: bool,
    size: u64,
    /// 修改时间，unix 秒
    mtime: i64,
};

/// FILETIME（1601-01-01 起的 100ns）→ unix 秒。比 1601 还早的值返回 0。
pub fn filetimeToUnix(t: FILETIME) i64 {
    const v = (@as(u64, t.high) << 32) | @as(u64, t.low);
    if (v == 0) return 0;
    const secs_1601 = v / 10_000_000;
    const epoch_diff: u64 = 11_644_473_600; // 1601→1970
    if (secs_1601 <= epoch_diff) return 0;
    return @intCast(secs_1601 - epoch_diff);
}

pub const Iter = struct {
    handle: *anyopaque,
    data: WIN32_FIND_DATAW,
    done: bool = false,
    took_first: bool = false,

    /// 给目录路径补 `\*`（已经带 `\` 结尾就不重复加）。
    pub fn open(dir_utf8: []const u8, wbuf: []u16) ?Iter {
        var n: usize = 0;
        const written = std.unicode.utf8ToUtf16Le(wbuf[0 .. wbuf.len - 2], dir_utf8) catch return null;
        n = written;
        if (n == 0) return null;
        if (wbuf[n - 1] != '\\' and wbuf[n - 1] != '/') {
            wbuf[n] = '\\';
            n += 1;
        }
        wbuf[n] = '*';
        n += 1;
        wbuf[n] = 0;
        var data = WIN32_FIND_DATAW{};
        const h = FindFirstFileW(@ptrCast(&wbuf[0]), &data) orelse return null;
        if (@intFromPtr(h) == INVALID_HANDLE_VALUE) return null;
        return .{ .handle = h, .data = data };
    }

    pub fn next(self: *Iter) ?Entry {
        if (self.done) return null;
        // 第一次 open 已经把第一条读进 data
        while (true) {
            const d = &self.data;
            const name_len = blk: {
                var i: usize = 0;
                while (i < d.name.len and d.name[i] != 0) : (i += 1) {}
                break :blk i;
            };
            const name = utf16NameToUtf8(d.name[0..name_len]) orelse "";
            const is_dir = (d.attributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
            const size = (@as(u64, d.size_high) << 32) | @as(u64, d.size_low);
            const mtime = filetimeToUnix(d.last_write);
            const first = !self.took_first;
            self.took_first = true;
            if (!first) {
                if (FindNextFileW(self.handle, d) == 0) {
                    self.done = true;
                    return null;
                }
            }
            if (!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) {
                return .{ .name = name, .is_dir = is_dir, .size = size, .mtime = mtime };
            }
            // 跳过 . / .. 继续下一条（循环会走 FindNext）
        }
    }

    pub fn close(self: *Iter) void {
        _ = FindClose(self.handle);
    }
};

/// 文件名缓冲：UTF-16 → UTF-8 写进一个全局固定表，返回切片。
/// （文件名最长 260 个 UTF-16，缓冲按 260*3 留够。）
var name_buf: [260 * 4]u8 = undefined;
fn utf16NameToUtf8(src: []const u16) ?[]const u8 {
    const n = std.unicode.utf16LeToUtf8(&name_buf, src) catch return null;
    return name_buf[0..n];
}

test "filetimeToUnix: 1601 与 1970 与已知时间" {
    try std.testing.expectEqual(@as(i64, 0), filetimeToUnix(.{ .low = 0, .high = 0 }));
    // 1970-01-01T00:00:00Z = 11644473600 * 10^7
    try std.testing.expectEqual(@as(i64, 0), filetimeToUnix(.{ .low = 0, .high = 0x019DB1DE }));
    // 2026-12-14 09:12 UTC → 1797239520 unix
    const v: u64 = (11_644_473_600 + 1_797_239_520) * 10_000_000;
    try std.testing.expectEqual(@as(i64, 1_797_239_520), filetimeToUnix(.{ .low = @truncate(v), .high = @truncate(v >> 32) }));
}
