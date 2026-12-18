//! 剪贴板文本读写（`CF_UNICODETEXT` 一路到底）。
//!
//! 只做两件事：把系统的 UTF-16 文本读成 UTF-8、把 UTF-8 写回 UTF-16。
//! 不碰其他格式（图片、HTML、RTF 都不做），也不管 `Ctrl+Insert` 这类老快捷键。
//!
//! 所有权规则记一下：`SetClipboardData` 成功那一刻，内存归系统，自己**不能**再 `GlobalFree`；
//! 失败才要自己收拾。`GetClipboardData` 拿到的是系统的那份，只读，不能锁太久也不能释放。

const std = @import("std");

/// 只是个不透明句柄，故意不 import window.zig——那边拖着 dx.zig，
/// 会让本文件没法单独 `zig test` 跑。
const HWND = ?*anyopaque;

pub const CF_UNICODETEXT: u32 = 13;

extern "user32" fn OpenClipboard(owner: ?*anyopaque) callconv(.winapi) i32;
extern "user32" fn CloseClipboard() callconv(.winapi) i32;
extern "user32" fn EmptyClipboard() callconv(.winapi) i32;
extern "user32" fn IsClipboardFormatAvailable(format: u32) callconv(.winapi) i32;
extern "user32" fn GetClipboardData(format: u32) callconv(.winapi) ?*anyopaque;
extern "user32" fn SetClipboardData(format: u32, mem: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GlobalAlloc(flags: u32, bytes: usize) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GlobalLock(mem: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GlobalUnlock(mem: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn GlobalFree(mem: ?*anyopaque) callconv(.winapi) ?*anyopaque;

const GMEM_MOVEABLE: u32 = 0x0002;

/// 一次读入的 UTF-16 码元上限：够放满 512 字节输入框而有余
const max_units = 2048;

/// 单个码点 → UTF-8（含增补平面）。返回字节数，0 = 非法码点。
fn cpToUtf8(cp: u32, out: *[4]u8) usize {
    if (cp < 0x80) {
        out[0] = @intCast(cp);
        return 1;
    }
    if (cp < 0x800) {
        out[0] = @intCast(0xC0 | (cp >> 6));
        out[1] = @intCast(0x80 | (cp & 0x3F));
        return 2;
    }
    if (cp < 0x10000) {
        out[0] = @intCast(0xE0 | (cp >> 12));
        out[1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        out[2] = @intCast(0x80 | (cp & 0x3F));
        return 3;
    }
    if (cp < 0x110000) {
        out[0] = @intCast(0xF0 | (cp >> 18));
        out[1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
        out[2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        out[3] = @intCast(0x80 | (cp & 0x3F));
        return 4;
    }
    return 0;
}

/// UTF-16 → UTF-8。写满 `out` 就停（不整体失败，粘贴宁可少一点也不要一个字都进不来）。
/// 孤立代理单元直接跳过。返回写入字节数。
pub fn utf16ToUtf8(units: []const u16, out: []u8) usize {
    var o: usize = 0;
    var i: usize = 0;
    while (i < units.len) {
        var cp: u32 = units[i];
        i += 1;
        if (cp >= 0xD800 and cp < 0xDC00) {
            if (i < units.len and units[i] >= 0xDC00 and units[i] < 0xE000) {
                cp = 0x10000 + ((cp - 0xD800) << 10) + (units[i] - 0xDC00);
                i += 1;
            } else continue; // 孤立高代理
        } else if (cp >= 0xDC00 and cp < 0xE000) {
            continue; // 孤立低代理
        }
        var b: [4]u8 = undefined;
        const n = cpToUtf8(cp, &b);
        if (n == 0) continue;
        if (o + n > out.len) break;
        @memcpy(out[o .. o + n], b[0..n]);
        o += n;
    }
    return o;
}

/// 读剪贴板里的文本，UTF-8 写进 `out`，返回长度；没有文本 / 打不开都返回 0。
pub fn readText(hwnd: HWND, out: []u8) usize {
    if (IsClipboardFormatAvailable(CF_UNICODETEXT) == 0) return 0;
    if (OpenClipboard(hwnd) == 0) return 0;
    defer _ = CloseClipboard();
    const h = GetClipboardData(CF_UNICODETEXT) orelse return 0;
    const p = GlobalLock(h) orelse return 0;
    defer _ = GlobalUnlock(h);
    // NUL 结尾，扫到 0 为止（上限兜住，免得遇到坏句柄走穿内存）
    const base: [*]const u16 = @ptrCast(@alignCast(p));
    var n: usize = 0;
    while (n < max_units and base[n] != 0) n += 1;
    return utf16ToUtf8(base[0..n], out);
}

/// 把 `s`（UTF-8）写进剪贴板。整段替换，返回是否成功。
pub fn writeText(hwnd: HWND, s: []const u8) bool {
    if (OpenClipboard(hwnd) == 0) return false;
    defer _ = CloseClipboard();
    if (EmptyClipboard() == 0) return false;

    // UTF-8 → UTF-16：最坏情况一个字 1 个码元、4 字 4 个码元，按字节数留够就行
    var units: [max_units + 2]u16 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const cp_len = std.unicode.utf8ByteSequenceLength(s[i]) catch break;
        if (i + cp_len > s.len) break;
        const cp = std.unicode.utf8Decode(s[i .. i + cp_len]) catch {
            i += 1; // 坏字节跳过，不整段失败
            continue;
        };
        i += cp_len;
        const room: usize = if (cp >= 0x10000) 2 else 1;
        if (n + room > max_units) break;
        if (room == 2) {
            const v = cp - 0x10000;
            units[n] = @intCast(0xD800 + (v >> 10));
            units[n + 1] = @intCast(0xDC00 + (v & 0x3FF));
        } else {
            units[n] = @intCast(cp);
        }
        n += room;
    }

    const bytes = (n + 1) * 2;
    const h = GlobalAlloc(GMEM_MOVEABLE, bytes) orelse return false;
    const p = GlobalLock(h) orelse {
        _ = GlobalFree(h);
        return false;
    };
    const dst: [*]u16 = @ptrCast(@alignCast(p));
    @memcpy(dst[0..n], units[0..n]);
    dst[n] = 0;
    _ = GlobalUnlock(h);
    // 交给系统：成功就别再碰这块内存
    if (SetClipboardData(CF_UNICODETEXT, h) == null) {
        _ = GlobalFree(h);
        return false;
    }
    return true;
}

// ---- 单测：只测纯转换，不碰真剪贴板（无桌面会话也能跑）----

test "utf16→utf8：ascii 与中文" {
    var out: [64]u8 = undefined;
    const units = [_]u16{ 'a', 'b', 0x4E2D, 0x6587 };
    const n = utf16ToUtf8(units[0..], out[0..]);
    try std.testing.expectEqualStrings("ab中文", out[0..n]);
}

test "utf16→utf8：代理对还原成 4 字节" {
    var out: [16]u8 = undefined;
    // U+1F600 = D83D DE00
    const units = [_]u16{ 'x', 0xD83D, 0xDE00, 'y' };
    const n = utf16ToUtf8(units[0..], out[0..]);
    try std.testing.expectEqualStrings("x\xF0\x9F\x98\x80y", out[0..n]);
}

test "utf16→utf8：缓冲满就截断在码点边界" {
    var out: [4]u8 = undefined;
    const units = [_]u16{ 0x4E2D, 0x6587, 0x5B57 };
    const n = utf16ToUtf8(units[0..], out[0..]);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqualStrings("中", out[0..n]);
}

test "utf16→utf8：孤立代理跳过" {
    var out: [8]u8 = undefined;
    const units = [_]u16{ 'a', 0xD83D, 'b' };
    const n = utf16ToUtf8(units[0..], out[0..]);
    try std.testing.expectEqualStrings("ab", out[0..n]);
}
