//! 拖放接收（`shell32` 的 DragAcceptFiles / DragQueryFileW）。
//!
//! 只做"收文件"这一半：注册、数个数、按 UTF-8 取路径、收尾 `DragFinish`。
//! 拖出（把文件从我们这拖到资源管理器）属于 OLE 拖放，要 `IDropSource`，另开一批。

const std = @import("std");
const windows = std.os.windows;

const HWND = windows.HWND;
const HDROP = windows.HANDLE;

extern "shell32" fn DragAcceptFiles(hwnd: HWND, accept: BOOL) callconv(.winapi) void;
extern "shell32" fn DragQueryFileW(drop: HDROP, file: u32, out: ?[*]u16, max: u32) callconv(.winapi) u32;
extern "shell32" fn DragFinish(drop: HDROP) callconv(.winapi) void;

/// `WM_DROPFILES` 的 wParam
pub const WM_DROPFILES: u32 = 0x0233;

const BOOL = windows.BOOL;

/// 让窗口收拖放。重复调用无害。
pub fn accept(hwnd: ?*anyopaque) void {
    DragAcceptFiles(@ptrCast(hwnd orelse return), .TRUE);
}

/// 这一次拖进来几个文件
pub fn count(drop: HDROP) usize {
    return DragQueryFileW(drop, 0xFFFF_FFFF, null, 0);
}

/// 取第 i 个路径（UTF-8，写进 `out`）；返回 null = 下标越界或转换失败。
pub fn path(drop: HDROP, i: usize, out: []u8) ?[]const u8 {
    const n = DragQueryFileW(drop, @intCast(i), null, 0);
    if (n == 0) return null;
    var buf: [1024]u16 = undefined;
    if (n >= buf.len) return null;
    const got = DragQueryFileW(drop, @intCast(i), &buf, buf.len);
    if (got == 0) return null;
    const len = std.unicode.utf16LeToUtf8(out, buf[0..got]) catch return null;
    return out[0..len];
}

/// 收尾：必须调，否则系统的拖放缓冲不释放
pub fn finish(drop: HDROP) void {
    DragFinish(drop);
}

test "drop：常量与导出" {
    try std.testing.expectEqual(@as(u32, 0x0233), WM_DROPFILES);
    _ = accept;
    _ = count;
    _ = path;
    _ = finish;
}
