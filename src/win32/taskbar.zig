//! 任务栏进度条 / 覆盖图标：`ITaskbarList3` 的薄封装。
//!
//! 为什么单独一个文件：任务栏按钮是 Explorer 的窗口，产品自己没有句柄，
//! 只能通过 COM 接口把"进度 / 状态 / 角标"告诉它。这个接口是 COM 不是普通 Win32，
//! 虚表顺序错了会调进别的槽位（而且不报错、只是没反应），所以把它隔离在一处，
//! 并在下面用注释把每个槽位号写清楚。
//!
//! 前置条件：调用线程必须是 STA（框架在创建对话框那条路上已经 `CoInitializeEx` 过；
//! 这里再调一次得到 `S_FALSE` 也算成功）。

const std = @import("std");
const w32 = @import("window.zig");

pub const HWND = ?*anyopaque;
pub const HICON = ?*anyopaque;

const GUID = extern struct { d1: u32, d2: u16, d3: u16, d4: [8]u8 };

/// {56FDF344-FD6D-11D0-958A-006097C9A090}
const CLSID_TaskbarList = GUID{
    .d1 = 0x56FDF344,
    .d2 = 0xFD6D,
    .d3 = 0x11D0,
    .d4 = .{ 0x95, 0x8A, 0x00, 0x60, 0x97, 0xC9, 0xA0, 0x90 },
};
/// {EA1AFB91-9E28-4B86-90E9-9E9F8A5EEFAF}
const IID_ITaskbarList3 = GUID{
    .d1 = 0xEA1AFB91,
    .d2 = 0x9E28,
    .d3 = 0x4B86,
    .d4 = .{ 0x90, 0xE9, 0x9E, 0x9F, 0x8A, 0x5E, 0xEF, 0xAF },
};

const CLSCTX_INPROC_SERVER: u32 = 1;
const COINIT_APARTMENTTHREADED: u32 = 0x2;
const S_FALSE: i32 = 1;

/// 进度状态。注意这些值是**位标志**（`TBPF_ERROR | TBPF_PAUSED` 表示"出错且暂停"），
/// 所以不写成枚举的 0..n。
pub const ProgressState = struct {
    pub const none: u32 = 0x0;
    pub const indeterminate: u32 = 0x1;
    pub const normal: u32 = 0x2;
    pub const error_red: u32 = 0x4;
    pub const paused: u32 = 0x8;
};

/// 缩略图工具栏按钮（`THUMBBUTTON`）。槽位顺序照 `shobjidl.h` 写死：
/// `DWORD iId; UINT iBitmap; HICON hIcon; WCHAR szTip[260]; DWORD dwFlags; DWORD dwMask;`
/// —— x64 上是 544 字节，`h_icon` 在 8 字节边界上。
pub const ThumbButton = extern struct {
    i_id: u32 = 0,
    i_bitmap: u32 = 0,
    h_icon: HICON = null,
    sz_tip: [260]u16 = @splat(0),
    dw_flags: u32 = 0,
    dw_mask: u32 = 0,
};

/// `dwMask`：告诉系统"哪些字段我填了"。只填图标 + 提示 + 状态。
pub const THB_BITMAP: u32 = 0x1;
pub const THB_ICON: u32 = 0x2;
pub const THB_TOOLTIP: u32 = 0x4;
pub const THB_FLAGS: u32 = 0x8;

/// `dwFlags`：按钮当前状态。
pub const THBF_ENABLED: u32 = 0x0;
pub const THBF_DISABLED: u32 = 0x1;
pub const THBF_DISMISSIBLE: u32 = 0x2;
pub const THBF_HIDDEN: u32 = 0x4;
pub const THBF_NOBACKGROUND: u32 = 0x8;

/// 点击通知：系统发 `WM_COMMAND`，`HIWORD(wParam)` = 这个值、`LOWORD(wParam)` = `iId`。
pub const THBN_CLICKED: u16 = 0x1800;

/// 往 `ThumbButton` 里写 UTF-8 提示，超出 259 个 UTF-16 码元就截断（留一个 NUL）。
/// 顺手把 `dw_mask` 打开 `THB_TOOLTIP` —— 忘记置位是这套接口最常见的不生效原因。
pub fn setTip(btn: *ThumbButton, text: []const u8) void {
    const cap = btn.sz_tip.len - 1;
    var n: usize = 0;
    var view = std.unicode.Utf8View.init(text) catch {
        // 非法 UTF-8：按字节退化成单字节，别让一个提示串把调用方拖崩
        for (text) |c| {
            if (n >= cap) break;
            btn.sz_tip[n] = c;
            n += 1;
        }
        btn.sz_tip[n] = 0;
        btn.dw_mask |= THB_TOOLTIP;
        return;
    };
    var it = view.iterator();
    while (it.nextCodepoint()) |c| {
        if (c < 0x10000) {
            if (n + 1 > cap) break;
            btn.sz_tip[n] = @intCast(c);
            n += 1;
        } else {
            if (n + 2 > cap) break;
            const v: u21 = c - 0x10000;
            btn.sz_tip[n] = @intCast(0xD800 + (v >> 10));
            btn.sz_tip[n + 1] = @intCast(0xDC00 + (v & 0x3FF));
            n += 2;
        }
    }
    btn.sz_tip[n] = 0;
    btn.dw_mask |= THB_TOOLTIP;
}

const Vtbl = extern struct { // IUnknown
    query_interface: *const fn (?*anyopaque, *const GUID, *?*anyopaque) callconv(.winapi) i32, // 0
    add_ref: *const fn (?*anyopaque) callconv(.winapi) u32, // 1
    release: *const fn (?*anyopaque) callconv(.winapi) u32, // 2
    // ITaskbarList
    hr_init: *const fn (?*anyopaque) callconv(.winapi) i32, // 3
    add_tab: *const fn (?*anyopaque, HWND) callconv(.winapi) i32, // 4
    delete_tab: *const fn (?*anyopaque, HWND) callconv(.winapi) i32, // 5
    activate_tab: *const fn (?*anyopaque, HWND) callconv(.winapi) i32, // 6
    set_active_alt: *const fn (?*anyopaque, HWND, i32) callconv(.winapi) i32, // 7
    // ITaskbarList2
    mark_fullscreen: *const fn (?*anyopaque, HWND, i32) callconv(.winapi) i32, // 8
    // ITaskbarList3
    set_progress_value: *const fn (?*anyopaque, HWND, u64, u64) callconv(.winapi) i32, // 9
    set_progress_state: *const fn (?*anyopaque, HWND, u32) callconv(.winapi) i32, // 10
    register_tab: *const fn (?*anyopaque, HWND, HWND) callconv(.winapi) i32, // 11
    unregister_tab: *const fn (?*anyopaque, HWND) callconv(.winapi) i32, // 12
    set_tab_order: *const fn (?*anyopaque, HWND, HWND) callconv(.winapi) i32, // 13
    set_tab_active: *const fn (?*anyopaque, HWND, HWND, u32) callconv(.winapi) i32, // 14
    thumb_bar_add_buttons: *const fn (?*anyopaque, HWND, u32, ?*anyopaque) callconv(.winapi) i32, // 15
    thumb_bar_update_buttons: *const fn (?*anyopaque, HWND, u32, ?*anyopaque) callconv(.winapi) i32, // 16
    thumb_bar_set_image_list: *const fn (?*anyopaque, HWND, ?*anyopaque) callconv(.winapi) i32, // 17
    set_overlay_icon: *const fn (?*anyopaque, HWND, HICON, ?[*:0]const u16) callconv(.winapi) i32, // 18
    set_thumbnail_tooltip: *const fn (?*anyopaque, HWND, ?[*:0]const u16) callconv(.winapi) i32, // 19
    set_thumbnail_clip: *const fn (?*anyopaque, HWND, ?*const w32.RECT) callconv(.winapi) i32, // 20
};

extern "ole32" fn CoCreateInstance(
    rclsid: *const GUID,
    outer: ?*anyopaque,
    clsctx: u32,
    riid: *const GUID,
    out: *?*anyopaque,
) callconv(.winapi) i32;
extern "ole32" fn CoInitializeEx(reserved: ?*anyopaque, coinit: u32) callconv(.winapi) i32;

/// 一个进程序列化实例。`init` 之后 `ok()` 为真才能调方法。
pub const Taskbar = struct {
    p: ?*anyopaque = null,

    pub fn init() Taskbar {
        // 已经初始过会返回 S_FALSE，同样可用；RPC_E_CHANGED_MODE(0x80010106) 表示
        // 这条线程是 MTA——任务栏接口在 MTA 下也能用，所以不当失败。
        const hr = CoInitializeEx(null, COINIT_APARTMENTTHREADED);
        _ = hr;
        var out: ?*anyopaque = null;
        const r = CoCreateInstance(&CLSID_TaskbarList, null, CLSCTX_INPROC_SERVER, &IID_ITaskbarList3, &out);
        if (r != 0 or out == null) return .{};
        const self = Taskbar{ .p = out };
        _ = self.vt().hr_init(out);
        return self;
    }

    pub fn ok(self: Taskbar) bool {
        return self.p != null;
    }

    fn vt(self: Taskbar) *const Vtbl {
        const obj: *const *const Vtbl = @ptrCast(@alignCast(self.p.?));
        return obj.*;
    }

    /// 设进度。`total = 0` 时系统显示"不定"（滚动的绿条）。
    pub fn setProgress(self: Taskbar, hwnd: HWND, done: u64, total: u64) i32 {
        if (self.p == null) return -1;
        return self.vt().set_progress_value(self.p, hwnd, done, total);
    }

    pub fn setState(self: Taskbar, hwnd: HWND, state: u32) i32 {
        if (self.p == null) return -1;
        return self.vt().set_progress_state(self.p, hwnd, state);
    }

    /// 在任务栏按钮右下角贴一个小角标（未读数之类）。传 null 清掉。
    pub fn setOverlay(self: Taskbar, hwnd: HWND, ico: HICON, desc: ?[*:0]const u16) i32 {
        if (self.p == null) return -1;
        return self.vt().set_overlay_icon(self.p, hwnd, ico, desc);
    }

    /// 往任务栏缩略图加按钮（最多 7 个，系统限制）。传至少 1 个；
    /// 想改图标/提示/状态用 `updateButtons`，别重复 `addButtons`（会整排重建、闪一下）。
    pub fn addButtons(self: Taskbar, hwnd: HWND, items: []const ThumbButton) i32 {
        if (self.p == null or items.len == 0) return -1;
        return self.vt().thumb_bar_add_buttons(self.p, hwnd, @intCast(items.len), @ptrCast(@constCast(items.ptr)));
    }

    /// 只改已有按钮的图标/提示/状态（按 `i_id` 对应）。
    pub fn updateButtons(self: Taskbar, hwnd: HWND, items: []const ThumbButton) i32 {
        if (self.p == null or items.len == 0) return -1;
        return self.vt().thumb_bar_update_buttons(self.p, hwnd, @intCast(items.len), @ptrCast(@constCast(items.ptr)));
    }

    pub fn deinit(self: *Taskbar) void {
        if (self.p) |p| {
            _ = self.vt().release(p);
            self.p = null;
        }
    }
};

test "进度状态位是位标志，可以叠加" {
    const both = ProgressState.error_red | ProgressState.paused;
    try std.testing.expectEqual(@as(u32, 0x0C), both);
    try std.testing.expectEqual(@as(u32, 0), ProgressState.none);
}

test "ThumbButton 布局与 THUMBBUTTON 一致（x64 上 544 字节）" {
    try std.testing.expectEqual(@as(usize, 544), @sizeOf(ThumbButton));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(ThumbButton, "sz_tip"));
}

test "setTip：ASCII / 中文 / 越界截断都留在 sz_tip 里并置 0" {
    var b = ThumbButton{ .i_id = 3 };
    setTip(&b, "next");
    try std.testing.expectEqual(@as(u16, 'n'), b.sz_tip[0]);
    try std.testing.expectEqual(@as(u16, 0), b.sz_tip[4]);
    try std.testing.expect(b.dw_mask & THB_TOOLTIP != 0);

    var c = ThumbButton{};
    setTip(&c, "下一首");
    try std.testing.expectEqual(@as(u16, 0x4E0B), c.sz_tip[0]);
    try std.testing.expectEqual(@as(u16, 0x9996), c.sz_tip[2]);
    try std.testing.expectEqual(@as(u16, 0), c.sz_tip[3]);

    // 300 个汉字 > 259 码元：必须截断且末位是 NUL，不能越界写
    var long: [300 * 3]u8 = undefined;
    var i: usize = 0;
    while (i < 300) : (i += 1) {
        long[i * 3 + 0] = 0xE4;
        long[i * 3 + 1] = 0xB8;
        long[i * 3 + 2] = 0x80;
    }
    var d = ThumbButton{};
    setTip(&d, &long);
    try std.testing.expectEqual(@as(u16, 0), d.sz_tip[259]);
    try std.testing.expectEqual(@as(u16, 0x4E00), d.sz_tip[258]);
}
