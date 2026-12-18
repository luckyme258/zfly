//! 窗口图标：从 `.ico` 文件加载，或退回系统默认应用图标。
//!
//! 为什么单独一个文件：zfly 没有走资源脚本（`.rc` / `.res`）那条路 —— 那要求
//! 构建链里多一道 `windres`，而 Zig 的 `addWindowsResource` 只有在目标工具链齐全时
//! 才可靠。窗口图标是运行时的事，`LoadImageW` 从文件拿就够了，消费方也不必为了
//! 一个图标改构建脚本。
//!
//! 两档尺寸分别设：`ICON_BIG`（Alt+Tab、任务栏的大图标）和 `ICON_SMALL`（标题栏
//! 左上角、任务栏的小图标）。只设一档在某些 DPI 下会被系统缩放成一个糊图标。

const std = @import("std");

pub const HICON = ?*anyopaque;

const IMAGE_ICON: u32 = 1;
const LR_LOADFROMFILE: u32 = 0x0000_0010;
const LR_DEFAULTSIZE: u32 = 0x0000_0040;
const WM_SETICON: u32 = 0x0080;
const ICON_SMALL: usize = 0;
const ICON_BIG: usize = 1;
/// `IDI_APPLICATION`：系统自带的「应用程序」图标
const IDI_APPLICATION: usize = 32512;
const SM_CXSMICON: i32 = 49;
const SM_CYSMICON: i32 = 50;

extern "user32" fn LoadImageW(
    hinst: ?*anyopaque,
    name: ?[*:0]const u16,
    typ: u32,
    cx: i32,
    cy: i32,
    flags: u32,
) callconv(.winapi) ?*anyopaque;
extern "user32" fn LoadIconW(hinst: ?*anyopaque, name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "user32" fn GetSystemMetrics(index: i32) callconv(.winapi) i32;
extern "user32" fn SendMessageW(hwnd: ?*anyopaque, msg: u32, wp: usize, lp: isize) callconv(.winapi) isize;
extern "user32" fn DestroyIcon(h: ?*anyopaque) callconv(.winapi) i32;

/// 一对图标句柄。`destroy` 之后不能再用，也不能交给系统释放。
pub const Set = struct {
    big: HICON = null,
    small: HICON = null,

    pub fn destroy(self: Set) void {
        // 两档可能是同一个句柄（系统默认图标就是），同一个只放一次
        if (self.big) |b| _ = DestroyIcon(b);
        if (self.small) |s| {
            if (self.big == null or s != self.big.?) _ = DestroyIcon(s);
        }
    }
};

/// 从 `.ico` 文件加载。文件不存在 / 不是图标 / 路径太长 → null。
pub fn fromIcoFile(path: []const u8) ?Set {
    if (path.len == 0) return null;
    var wbuf: [1024]u16 = undefined;
    const n = putUtf16(&wbuf, path) orelse return null;
    wbuf[n] = 0;

    const big = LoadImageW(null, @ptrCast(&wbuf), IMAGE_ICON, 0, 0, LR_LOADFROMFILE | LR_DEFAULTSIZE);
    const small = LoadImageW(
        null,
        @ptrCast(&wbuf),
        IMAGE_ICON,
        @max(1, GetSystemMetrics(SM_CXSMICON)),
        @max(1, GetSystemMetrics(SM_CYSMICON)),
        LR_LOADFROMFILE,
    );
    if (big == null and small == null) return null;
    return .{ .big = big, .small = small };
}

/// 系统默认应用图标。拿不到就返回 null（调用方什么都不用做）。
pub fn systemDefault() ?Set {
    const h = LoadIconW(null, @ptrFromInt(IDI_APPLICATION));
    if (h == null) return null;
    return .{ .big = h, .small = h };
}

/// 把图标挂到窗口上（两档都设）。`s` 为空时什么都不做。
pub fn apply(hwnd: ?*anyopaque, s: Set) void {
    if (s.big) |b| _ = SendMessageW(hwnd, WM_SETICON, ICON_BIG, @intCast(@intFromPtr(b)));
    if (s.small) |m| _ = SendMessageW(hwnd, WM_SETICON, ICON_SMALL, @intCast(@intFromPtr(m)));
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

test "icon.putUtf16：中文路径与截断" {
    var buf: [8]u16 = undefined;
    const n = putUtf16(&buf, "图标.ico").?;
    try std.testing.expectEqual(@as(usize, 6), n);
    try std.testing.expectEqual(@as(u16, 0x56FE), buf[0]);
    // 8 个汉字 = 8 个 u16，再加结尾 NUL 就超了 8 格，必须判不下
    try std.testing.expect(putUtf16(&buf, "图标图标图标图标") == null);
}
