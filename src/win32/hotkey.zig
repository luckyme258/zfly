//! 全局热键：`RegisterHotKey` 的薄封装。
//!
//! 为什么单独一个文件：全局热键跟窗口键盘消息是两套东西——热键由系统在**任何**前台程序下
//! 命中，命中后以 `WM_HOTKEY` 投进我们的消息队列（热键 id 在 `w_param` 里）。
//! 规则也特殊：同一次运行里 id 不能重、`MOD_NOREPEAT` 才不连发、注销漏了会一直占着
//! 那个组合直到进程退出。散着写很容易只登记不注销。

const std = @import("std");

pub const HWND = ?*anyopaque;

/// 修饰键。`NOREPEAT` 建议一直带上：不带的话按住会连发成一串 `WM_HOTKEY`。
pub const MOD_ALT: u32 = 0x0001;
pub const MOD_CONTROL: u32 = 0x0002;
pub const MOD_SHIFT: u32 = 0x0004;
pub const MOD_WIN: u32 = 0x0008;
pub const MOD_NOREPEAT: u32 = 0x4000;

/// `WM_HOTKEY`
pub const WM_HOTKEY: u32 = 0x0312;

extern "user32" fn RegisterHotKey(hwnd: HWND, id: i32, mods: u32, vk: u32) callconv(.winapi) i32;
extern "user32" fn UnregisterHotKey(hwnd: HWND, id: i32) callconv(.winapi) i32;

/// 登记一个全局热键。返回 false 通常是"这个组合已经被别的程序占了"。
pub fn register(hwnd: HWND, id: u32, mods: u32, vk: u32) bool {
    return RegisterHotKey(hwnd, @intCast(id), mods, vk) != 0;
}

pub fn unregister(hwnd: HWND, id: u32) bool {
    return UnregisterHotKey(hwnd, @intCast(id)) != 0;
}

/// 把 `MOD_*` 组合与虚拟键码写成给人看的一行（日志、设置页展示用）。
/// 只处理常见的 `A-Z` / `0-9` / `F1-F12`，其余给十六进制。
pub fn describe(buf: []u8, mods: u32, vk: u32) []const u8 {
    var n: usize = 0;
    const pre = [_]struct { m: u32, s: []const u8 }{
        .{ .m = MOD_CONTROL, .s = "Ctrl" },
        .{ .m = MOD_ALT, .s = "Alt" },
        .{ .m = MOD_SHIFT, .s = "Shift" },
        .{ .m = MOD_WIN, .s = "Win" },
    };
    for (pre) |p| {
        if (mods & p.m == 0) continue;
        if (n != 0) {
            if (n + 1 > buf.len) return buf[0..0];
            buf[n] = '+';
            n += 1;
        }
        if (n + p.s.len > buf.len) return buf[0..0];
        @memcpy(buf[n .. n + p.s.len], p.s);
        n += p.s.len;
    }
    if (n != 0) {
        if (n + 1 > buf.len) return buf[0..0];
        buf[n] = '+';
        n += 1;
    }
    if (vk >= 'A' and vk <= 'Z') {
        if (n + 1 > buf.len) return buf[0..0];
        buf[n] = @intCast(vk);
        n += 1;
    } else if (vk >= '0' and vk <= '9') {
        if (n + 1 > buf.len) return buf[0..0];
        buf[n] = @intCast(vk);
        n += 1;
    } else if (vk >= 0x70 and vk <= 0x7B) {
        var tmp: [8]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "F{d}", .{vk - 0x6F}) catch return buf[0..0];
        if (n + s.len > buf.len) return buf[0..0];
        @memcpy(buf[n .. n + s.len], s);
        n += s.len;
    } else {
        var tmp: [8]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "0x{X:0>2}", .{vk}) catch return buf[0..0];
        if (n + s.len > buf.len) return buf[0..0];
        @memcpy(buf[n .. n + s.len], s);
        n += s.len;
    }
    return buf[0..n];
}

test "热键描述：组合顺序固定，未知键给十六进制" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Ctrl+Alt+F9", describe(&buf, MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, 0x78));
    try std.testing.expectEqualStrings("Shift+A", describe(&buf, MOD_SHIFT, 'A'));
    try std.testing.expectEqualStrings("0x2C", describe(&buf, 0, 0x2C));
}
