//! 通知区图标（托盘）：`Shell_NotifyIconW` 的封装，外加一个右键菜单。
//!
//! 为什么单独一个文件：托盘是"窗口之外的状态"——图标属于 Explorer（`Shell_TrayWnd`），
//! 生命周期由我们通过 `NIM_ADD` / `NIM_DELETE` 显式管，进程被强杀时图标不会自己走掉，
//! 而且 Explorer 重启会清空所有图标，必须靠广播消息 `TaskbarCreated` 重新挂回去。
//! 这三件事都容易漏，放在一处比散在 wndproc 里好。
//!
//! 约定：
//! - 回调消息用 `WM_APP + 100 + id`，窗口过程按这个区间认得出来。
//! - 用第 4 版协议（`NOTIFYICON_VERSION_4`）：事件的低 16 位是事件码、高 16 位是图标 id，
//!   鼠标坐标在 wParam 里。第 3 版及以前是把 wParam/lParam 塞进原始鼠标消息，各版本
//!   语义不一样，混着写会得到"右键当左键"这种鬼现象。
//! - 右键菜单是 Win32 的 `TrackPopupMenu`（**不是**框架自绘菜单）：托盘图标在别人的
//!   窗口里，菜单必须由系统在鼠标处弹出，自绘面板没有可靠的落点。

const std = @import("std");

pub const HWND = ?*anyopaque;
pub const HMENU = ?*anyopaque;
pub const HICON = ?*anyopaque;

// ---- Shell_NotifyIcon ----
const NIM_ADD: u32 = 0;
const NIM_MODIFY: u32 = 1;
const NIM_DELETE: u32 = 2;
const NIM_SETVERSION: u32 = 4;

const NIF_MESSAGE: u32 = 0x0000_0001;
const NIF_ICON: u32 = 0x0000_0002;
const NIF_TIP: u32 = 0x0000_0004;
const NIF_INFO: u32 = 0x0000_0010;
const NIF_SHOWTIP: u32 = 0x0000_0080;

/// 第 4 版：事件码/ids 拆到 lParam 的高低字，坐标在 wParam（推荐值，Win2000+）
pub const NOTIFYICON_VERSION_4: u32 = 4;

/// 托盘回调里的事件码（第 4 版，lParam 低 16 位）
pub const NIN_SELECT: u32 = 0x0400; // 左键单击
pub const NIN_KEYSELECT: u32 = 0x0401; // 键盘选中（空格）
pub const WM_CONTEXTMENU: u32 = 0x007B; // 右键（也用于键盘菜单键）
pub const NIN_BALLOONUSERCLICK: u32 = 0x0405;
pub const NIN_BALLOONTIMEOUT: u32 = 0x0404;

// 气泡通知的图标类型
pub const NIIF_NONE: u32 = 0;
pub const NIIF_INFO: u32 = 0x1;
pub const NIIF_WARNING: u32 = 0x2;
pub const NIIF_ERROR: u32 = 0x3;
/// 不播放通知音
pub const NIIF_NOSOUND: u32 = 0x10;

const GUID = extern struct { d1: u32, d2: u16, d3: u16, d4: [8]u8 };

/// `NotifyIconDataW`（`NOTIFYICONDATAW` 的 v4 形态）。
///
/// 大小是 ABI 的一部分：`cb_size` 必须等于系统期望的那个版本的结构体大小，
/// 给大了系统按自己那份读、给小了字段不生效。所以这里定死结构并做尺寸断言。
pub const Data = extern struct {
    cb_size: u32,
    hwnd: HWND,
    id: u32,
    flags: u32,
    cb_msg: u32,
    h_icon: HICON,
    tip: [128]u16,
    state: u32,
    state_mask: u32,
    info: [256]u16,
    timeout_or_version: u32,
    info_title: [64]u16,
    info_flags: u32,
    guid_item: GUID,
    h_balloon_icon: HICON,

    pub fn init(hwnd: HWND, id: u32, cb_msg: u32) Data {
        var d = std.mem.zeroes(Data);
        d.cb_size = @sizeOf(Data);
        d.hwnd = hwnd;
        d.id = id;
        d.cb_msg = cb_msg;
        return d;
    }

    /// 写 tooltip（最多 127 个 UTF-16 单元，超了截断——托盘提示本来就放不下更多）
    pub fn setTip(self: *Data, text: []const u8) void {
        self.flags |= NIF_TIP;
        putUtf16(&self.tip, text);
    }

    pub fn setIcon(self: *Data, icon: HICON) void {
        if (icon == null) return;
        self.flags |= NIF_ICON;
        self.h_icon = icon;
    }

    pub fn setBalloon(self: *Data, title: []const u8, text: []const u8, flags: u32) void {
        self.flags |= NIF_INFO;
        self.info_flags = flags;
        putUtf16(&self.info_title, title);
        putUtf16(&self.info, text);
    }
};

comptime {
    // NOTIFYICONDATAW 在 64 位下是 976 字节；对不上说明字段布局错了
    if (@sizeOf(Data) != 976) @compileError("NOTIFYICONDATAW 尺寸错了（应为 976）");
}

extern "shell32" fn Shell_NotifyIconW(msg: u32, data: *Data) callconv(.winapi) i32;
extern "user32" fn RegisterWindowMessageW(name: [*:0]const u16) callconv(.winapi) u32;
extern "user32" fn CreatePopupMenu() callconv(.winapi) HMENU;
extern "user32" fn DestroyMenu(menu: HMENU) callconv(.winapi) i32;
extern "user32" fn AppendMenuW(menu: HMENU, flags: u32, id: usize, item: ?[*:0]const u16) callconv(.winapi) i32;
extern "user32" fn TrackPopupMenu(
    menu: HMENU,
    flags: u32,
    x: i32,
    y: i32,
    reserved: i32,
    hwnd: HWND,
    rect: ?*const anyopaque,
) callconv(.winapi) i32;

const MF_STRING: u32 = 0x0000;
const MF_SEPARATOR: u32 = 0x0800;
const MF_CHECKED: u32 = 0x0008;
const MF_GRAYED: u32 = 0x0001;

const TPM_RETURNCMD: u32 = 0x0100;
const TPM_RIGHTBUTTON: u32 = 0x0002;
const TPM_NONOTIFY: u32 = 0x0080;

/// 把 UTF-8 写进定宽 UTF-16 缓冲：截断、始终补 0。
fn putUtf16(buf: []u16, s: []const u8) void {
    if (buf.len == 0) return;
    @memset(buf, 0);
    var n: usize = 0;
    var view = std.unicode.Utf8View.initUnchecked(s);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        // 尾部留一个 0
        if (n + 1 >= buf.len) break;
        if (cp < 0x10000) {
            buf[n] = @intCast(cp);
            n += 1;
        } else {
            if (n + 2 >= buf.len) break;
            const v = cp - 0x10000;
            buf[n] = @intCast(0xD800 + (v >> 10));
            buf[n + 1] = @intCast(0xDC00 + (v & 0x3FF));
            n += 2;
        }
    }
}

/// 托盘回调消息号：`WM_APP + 100 + id`。窗口过程靠它认出"这是我的托盘事件"。
pub fn callbackMessage(id: u32) u32 {
    return 0x8000 + 100 + (id & 0x7F);
}

/// 挂上图标。失败一般意味着 Explorer 还没起好（登录初期）或图标数量到上限。
pub fn add(data: *Data) bool {
    return Shell_NotifyIconW(NIM_ADD, data) != 0;
}

/// 改图标 / 提示 / 气泡。`data.flags` 决定改哪几项。
pub fn modify(data: *Data) bool {
    return Shell_NotifyIconW(NIM_MODIFY, data) != 0;
}

/// 摘掉图标。**进程退出前必须调**，否则 Explorer 里会留一个死图标直到鼠标划过去。
pub fn remove(data: *Data) bool {
    // 第 4 版协议下，删除时 cb_msg 必须还在，否则某些版本会拒绝
    return Shell_NotifyIconW(NIM_DELETE, data) != 0;
}

/// 切到第 4 版协议：之后事件的低 16 位是事件码、高 16 位是图标 id。
pub fn setVersion(data: *Data, version: u32) bool {
    var d = data.*;
    d.timeout_or_version = version;
    return Shell_NotifyIconW(NIM_SETVERSION, &d) != 0;
}

/// 显示气泡通知（托盘图标那条小横幅）。
pub fn balloon(data: *Data, title: []const u8, text: []const u8, flags: u32) bool {
    var d = data.*;
    d.flags |= NIF_INFO;
    d.info_flags = flags;
    putUtf16(&d.info_title, title);
    putUtf16(&d.info, text);
    return Shell_NotifyIconW(NIM_MODIFY, &d) != 0;
}

/// `TaskbarCreated`：Explorer 重启后广播这条消息，收到就要把图标重新挂上。
/// 结果缓存：这条消息的 id 每次开机都可能不同，不能写成常量。
pub fn taskbarCreated() u32 {
    const S = struct {
        var cached: u32 = 0;
    };
    if (S.cached == 0) {
        const name = std.unicode.utf8ToUtf16LeStringLiteral("TaskbarCreated");
        S.cached = RegisterWindowMessageW(name);
    }
    return S.cached;
}

// ---- 右键菜单 ----

/// 一个菜单项。`sep = true` 时只画一条分隔线，`label` / `cmd` 被忽略。
pub const Item = struct {
    label: []const u8 = "",
    cmd: u32 = 0,
    sep: bool = false,
    checked: bool = false,
    enabled: bool = true,
};

/// 按 `items` 建一个弹出菜单。返回的句柄用完必须 `destroyMenu`。
pub fn buildMenu(items: []const Item) ?HMENU {
    const menu = CreatePopupMenu() orelse return null;
    var buf: [128]u16 = undefined;
    for (items) |it| {
        if (it.sep) {
            _ = AppendMenuW(menu, MF_SEPARATOR, 0, null);
            continue;
        }
        var flags: u32 = MF_STRING;
        if (it.checked) flags |= MF_CHECKED;
        if (!it.enabled) flags |= MF_GRAYED;
        putUtf16(&buf, it.label);
        _ = AppendMenuW(menu, flags, it.cmd, @ptrCast(&buf));
    }
    return menu;
}

pub fn destroyMenu(menu: HMENU) void {
    _ = DestroyMenu(menu);
}

/// 在鼠标处弹菜单并等用户选。返回选中的 `cmd`，取消返回 0。
///
/// 两处必须照做，否则菜单"点别处不关"：
/// 1. 弹之前 `SetForegroundWindow`——菜单属于我们的线程，不抢前台就会一直挂着；
/// 2. 弹完 `PostMessage(WM_NULL)`——把前台还回去。
pub fn trackMenu(menu: HMENU, hwnd: HWND, x: i32, y: i32) u32 {
    const w32 = @import("window.zig");
    _ = w32.SetForegroundWindow(hwnd);
    const r = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON | TPM_NONOTIFY, x, y, 0, hwnd, null);
    // 这条空消息是官方示例里的收尾：让菜单线程把前台交还
    _ = w32.PostMessageW(hwnd, 0x0000, 0, 0);
    if (r <= 0) return 0;
    return @intCast(r);
}

/// 从回调的 wParam / lParam 里拆出「事件码、图标 id、屏幕坐标」。
/// 第 4 版协议：`lParam` 低 16 位事件、高 16 位 id；`wParam` 低 16 位 x、高 16 位 y。
pub const Hit = struct {
    event: u32,
    id: u32,
    x: i32,
    y: i32,
};

pub fn decode(w_param: usize, l_param: isize) Hit {
    const lp: usize = @bitCast(l_param);
    return .{
        .event = @intCast(lp & 0xFFFF),
        .id = @intCast((lp >> 16) & 0xFFFF),
        .x = @as(i16, @bitCast(@as(u16, @truncate(w_param & 0xFFFF)))),
        .y = @as(i16, @bitCast(@as(u16, @truncate((w_param >> 16) & 0xFFFF)))),
    };
}

test "托盘回调消息号落在 WM_APP 之后、互不冲突" {
    const a = callbackMessage(1);
    const b = callbackMessage(2);
    try std.testing.expect(a >= 0x8000);
    try std.testing.expect(a != b);
    // id 按 7 位取模：id=0x81 和 id=1 落在同一个消息号（区间因此只有 128 格）
    try std.testing.expectEqual(callbackMessage(1), callbackMessage(0x81));
    try std.testing.expect(callbackMessage(0x7F) < 0x8000 + 100 + 0x80);
}

test "decode 拆得出事件码、id 和坐标（含负坐标）" {
    // lParam = (id << 16) | NIN_SELECT，wParam = (y << 16) | x
    const id: usize = 3;
    const lp: usize = (id << 16) | NIN_SELECT;
    const wp: usize = (@as(usize, @bitCast(@as(isize, -40))) & 0xFFFF) << 16 | (@as(usize, 1920));
    const h = decode(wp, @bitCast(lp));
    try std.testing.expectEqual(NIN_SELECT, h.event);
    try std.testing.expectEqual(@as(u32, 3), h.id);
    try std.testing.expectEqual(@as(i32, 1920), h.x);
    try std.testing.expectEqual(@as(i32, -40), h.y);
}

test "菜单项截断不越界、始终以 0 收尾" {
    var buf: [8]u16 = undefined;
    putUtf16(&buf, "abcdefghijklmn");
    try std.testing.expectEqual(@as(u16, 0), buf[7]);
    try std.testing.expectEqual(@as(u16, 'a'), buf[0]);
    // 中文一个字一个 UTF-16 单元
    putUtf16(&buf, "托盘图标");
    try std.testing.expectEqual(@as(u16, '托'), buf[0]);
    try std.testing.expectEqual(@as(u16, 0), buf[4]);
}
