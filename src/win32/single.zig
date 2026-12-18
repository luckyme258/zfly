//! 单实例：同名互斥体 + 把已有窗口提到前台。
//!
//! 为什么框架要管这个：`zfly.ini` 是**一个进程一份**的窗口位置记录。开两个实例，
//! 两个都会去写同一份 ini，谁最后退出谁说了算，位置就随机漂。音频、数据库、
//! 缓存目录这类东西同理，所以「只允许一个实例」几乎是桌面应用的默认需求。
//!
//! 用法（拿不到就把自己关掉）：
//! ```zig
//! if (!app.claimSingleInstance("myapp")) return;   // 已有实例已被提到前台
//! ```
//!
//! 名字建议带上产品或厂商前缀，避免和别的程序撞车。互斥体建在 `Local\` 命名空间
//! （每登录会话一个），这样同一台机器上两个用户各开一份互不干扰。

const std = @import("std");

const ERROR_ALREADY_EXISTS: u32 = 183;
const SW_RESTORE: i32 = 9;

extern "kernel32" fn CreateMutexW(
    attrs: ?*anyopaque,
    initial_owner: i32,
    name: [*:0]const u16,
) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn CloseHandle(h: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "user32" fn FindWindowW(cls: ?[*:0]const u16, title: ?[*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "user32" fn IsIconic(h: ?*anyopaque) callconv(.winapi) i32;
extern "user32" fn ShowWindow(h: ?*anyopaque, cmd: i32) callconv(.winapi) i32;
extern "user32" fn SetForegroundWindow(h: ?*anyopaque) callconv(.winapi) i32;

/// 抢到的互斥体。必须在进程活着期间一直持有 —— 提前 `release` 等于把
/// 「已经有实例」这个事实抹掉，第二个进程会以为自己才是第一个。
pub const Claim = struct {
    handle: ?*anyopaque,
    /// true 表示这个名字已经有人在用了（即本进程是后来者）
    already: bool,

    pub fn release(self: Claim) void {
        if (self.handle) |h| _ = CloseHandle(h);
    }
};

/// 申请一个进程级单实例名字。返回 null 只在系统调用失败时（几乎不会发生）。
pub fn claim(name: []const u8) ?Claim {
    if (name.len == 0) return null;
    // `Local\` 前缀：同一登录会话内唯一，不同用户各开一份互不影响
    var buf: [512]u16 = undefined;
    const keep = putUtf16(&buf, "Local\\") orelse return null;
    const n = putUtf16(buf[keep..], name) orelse return null;
    buf[keep + n] = 0;

    const h = CreateMutexW(null, 0, @ptrCast(&buf)) orelse return null;
    // 注意：名字已存在时 CreateMutexW 仍然返回有效句柄，靠 GetLastError 区分
    const already = GetLastError() == ERROR_ALREADY_EXISTS;
    return .{ .handle = h, .already = already };
}

/// 把同类名的已有窗口提到前台（最小化的先还原）。
///
/// 用 `FindWindowW(类名, null)` 找，所以只对**同类名**的窗口有效 —— zfly 的类名
/// 是 `ZflyMain`，多窗口场景下拿到的是系统返回的第一个。找不到返回 false。
pub fn activate(class_name: []const u8) bool {
    if (class_name.len == 0) return false;
    var buf: [256]u16 = undefined;
    const n = putUtf16(&buf, class_name) orelse return false;
    buf[n] = 0;

    const h = FindWindowW(@ptrCast(&buf), null) orelse return false;
    if (IsIconic(h) != 0) _ = ShowWindow(h, SW_RESTORE);
    _ = SetForegroundWindow(h);
    return true;
}

/// 关掉 `Claim.handle`（或 App 里存着的那个句柄）。传 null 什么都不做。
pub fn closeHandle(h: ?*anyopaque) void {
    if (h) |x| _ = CloseHandle(x);
}

/// UTF-8 → UTF-16（不补 NUL）；放不下返回 null。
fn putUtf16(dst: []u16, s: []const u8) ?usize {
    var n: usize = 0;
    var it = std.unicode.Utf8View.init(s) catch return null;
    var cp = it.iterator();
    while (cp.nextCodepoint()) |c| {
        const need: usize = if (c < 0x10000) 1 else 2;
        if (n + need + 1 > dst.len) return null;
        if (c < 0x10000) {
            dst[n] = @intCast(c);
            n += 1;
        } else {
            const v = c - 0x10000;
            dst[n] = @intCast(0xD800 + (v >> 10));
            dst[n + 1] = @intCast(0xDC00 + (v & 0x3FF));
            n += 2;
        }
    }
    return n;
}

test "single.putUtf16：名字拼接与截断" {
    var buf: [16]u16 = undefined;
    const keep = putUtf16(&buf, "Local\\").?;
    try std.testing.expectEqual(@as(usize, 6), keep);
    const n = putUtf16(buf[keep..], "我的应用").?;
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expect(putUtf16(&buf, "aaaaaaaaaaaaaaaaaaaa") == null);
}
