//! Win32 窗口 + 消息循环（M0：单窗口主线模型）

const std = @import("std");
const dx = @import("../d3d11_backend/dx.zig");

pub const HINSTANCE = ?*anyopaque;
pub const WPARAM = usize;
pub const LPARAM = isize;
pub const LRESULT = isize;
pub const WndProc = *const fn (HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT;

pub const HWND = ?*anyopaque;

pub const POINT = extern struct { x: i32, y: i32 };
pub const RECT = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
pub const MSG = extern struct {
    hwnd: HWND,
    message: u32,
    w_param: WPARAM,
    l_param: LPARAM,
    time: u32,
    pt: POINT,
    private: u32,
};
pub const WNDCLASSEXW = extern struct {
    cb_size: u32,
    style: u32,
    lpfn_wndproc: ?WndProc,
    cb_cls_extra: i32,
    cb_wnd_extra: i32,
    h_instance: HINSTANCE,
    h_icon: ?*anyopaque,
    h_cursor: ?*anyopaque,
    hbr_background: ?*anyopaque,
    lpsz_menu_name: ?[*:0]const u16,
    lpsz_class_name: [*:0]const u16,
    h_icon_sm: ?*anyopaque,
};

pub extern "user32" fn RegisterClassExW(*const WNDCLASSEXW) callconv(.winapi) u16;
pub extern "user32" fn CreateWindowExW(u32, [*:0]const u16, [*:0]const u16, u32, i32, i32, i32, i32, HWND, ?*anyopaque, HINSTANCE, ?*anyopaque) callconv(.winapi) HWND;
pub extern "user32" fn DefWindowProcW(HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT;
pub extern "user32" fn SetWindowLongPtrW(HWND, i32, LONG_PTR) callconv(.winapi) LONG_PTR;
pub extern "user32" fn GetWindowLongPtrW(HWND, i32) callconv(.winapi) LONG_PTR;
pub const GWLP_USERDATA: i32 = -21;
pub const LONG_PTR = isize;

// ---- IME 上下文 ----
// Win11 的微软拼音是 TSF 输入法，对本窗口只能通过 IMM32 兼容桥投 `WM_IME_*`，
// 而桥成立的前提是窗口有输入上下文。实测本机连记事本的 `ImmGetContext` 都返回 NULL，
// zfly 自然一条 `WM_IME_*` 都收不到——拼音字母直接当普通字符落进输入框（无组合串、无候选）。
// 所以创建窗口后主动建一个上下文并关联上。
extern "imm32" fn ImmCreateContext() callconv(.winapi) ?*anyopaque;
extern "imm32" fn ImmAssociateContext(HWND, ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "imm32" fn ImmReleaseContext(HWND, ?*anyopaque) callconv(.winapi) i32;
extern "imm32" fn ImmGetContext(HWND) callconv(.winapi) ?*anyopaque;

/// 给窗口挂一个 IME 上下文。返回是否挂上（打印结果，IME 不工作时要能一眼看出原因）
pub fn bindIme(hwnd: HWND) bool {
    const himc = ImmCreateContext() orelse {
        std.debug.print("[ime] ImmCreateContext 失败\n", .{});
        return false;
    };
    if (ImmAssociateContext(hwnd, himc)) |old| _ = ImmReleaseContext(hwnd, old);
    const got = ImmGetContext(hwnd);
    if (got) |c| {
        _ = ImmReleaseContext(hwnd, c);
        std.debug.print("[ime] 窗口 IME 上下文已挂上\n", .{});
        return true;
    }
    std.debug.print("[ime] ImmGetContext 仍为 NULL（系统 IMM32 层不可用）\n", .{});
    return false;
}
pub extern "user32" fn ShowWindow(HWND, i32) callconv(.winapi) i32;
pub extern "user32" fn SetForegroundWindow(HWND) callconv(.winapi) i32;
pub extern "user32" fn UpdateWindow(HWND) callconv(.winapi) i32;
pub extern "user32" fn PeekMessageW(*MSG, HWND, u32, u32, u32) callconv(.winapi) i32;
pub extern "user32" fn TranslateMessage(*const MSG) callconv(.winapi) i32;
pub extern "user32" fn DispatchMessageW(*const MSG) callconv(.winapi) LRESULT;
pub extern "user32" fn WaitMessage() callconv(.winapi) i32;
pub extern "user32" fn PostQuitMessage(i32) callconv(.winapi) void;
pub extern "user32" fn GetModuleHandleW(?[*:0]const u16) callconv(.winapi) HINSTANCE;
pub extern "user32" fn LoadCursorW(HINSTANCE, u32) callconv(.winapi) ?*anyopaque;
pub extern "user32" fn GetClientRect(HWND, *RECT) callconv(.winapi) i32;
pub extern "user32" fn SetWindowPos(HWND, HWND, i32, i32, i32, i32, u32) callconv(.winapi) i32;
pub extern "user32" fn GetDpiForWindow(HWND) callconv(.winapi) u32;
pub extern "user32" fn GetDpiForSystem() callconv(.winapi) u32;
pub extern "user32" fn SetProcessDpiAwarenessContext(isize) callconv(.winapi) i32;
pub extern "user32" fn InvalidateRect(HWND, ?*const RECT, i32) callconv(.winapi) i32;
pub extern "user32" fn ValidateRect(HWND, ?*const RECT) callconv(.winapi) i32;
/// TRACKMOUSEEVENT：注册「鼠标离开窗口」通知。不注册就收不到 WM_MOUSELEAVE，
/// hover 会永久残留（鼠标移走后行还是高亮色）。
pub const TRACKMOUSEEVENT = extern struct {
    cb_size: u32,
    dw_flags: u32,
    hwnd_track: HWND,
    dw_hover_time: u32,
};
pub extern "user32" fn TrackMouseEvent(*TRACKMOUSEEVENT) callconv(.winapi) i32;
pub const TME_LEAVE: u32 = 0x0000_0002;

/// 定时器：只给"光标闪烁"用。id 传 0 由系统在窗口内分配，返回非 0 才算成功；
/// 关的时候必须把这个 id 交回去。WM_TIMER 只在有窗口消息时才投递，不破坏"静止不出帧"。
pub extern "user32" fn SetTimer(HWND, usize, u32, ?*const anyopaque) callconv(.winapi) usize;
pub extern "user32" fn KillTimer(HWND, usize) callconv(.winapi) i32;
pub const WM_TIMER: u32 = 0x0113;
pub const WM_COMMAND: u32 = 0x0111;
pub const WM_APP: u32 = 0x8000;
/// 框架的"唤醒出一帧"消息号。窗口过程收到它就走 `hookEvent(.wake)`；
/// 外部线程（`net_worker`）要叫醒 UI 也投这一条。**两端必须同号**，
/// 所以号码只在这里定义一次，`app.zig` 与 `net_worker.zig` 都从这里取。
pub const WM_WAKE: u32 = WM_APP + 1;

// ---- DWM：标题栏外观 ----
// 记一条硬约束：**系统标题栏(caption)永远不透明**，DWMWA 里没有任何接受 alpha 的项。
// 想要"标题栏带透明度"，只能把 caption 收进客户区自绘（WM_NCCALCSIZE 抹掉 NC）。
pub const DWMWA_USE_IMMERSIVE_DARK_MODE: u32 = 20; // Win10 1809+（老 build 认 19）
pub const DWMWA_CAPTION_COLOR: u32 = 35; // 任意 RGB，**无 alpha**，Win11 22H2 / 22621+
pub const DWMWA_TEXT_COLOR: u32 = 36;
pub const DWMWA_BORDER_COLOR: u32 = 37;

pub extern "dwmapi" fn DwmSetWindowAttribute(HWND, u32, *const anyopaque, u32) callconv(.winapi) i32;

/// 暗色标题栏：只有开/关两档，零开销（DWM 本来就在合成 caption，只是换色）
pub fn setCaptionDark(hwnd: HWND, dark: bool) bool {
    var on: u32 = if (dark) 1 else 0;
    if (DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &on, @sizeOf(u32)) == 0) return true;
    // 1809~1903 这批 build 认的是 19
    return DwmSetWindowAttribute(hwnd, 19, &on, @sizeOf(u32)) == 0;
}

/// 自定义标题栏底色（COLORREF = 0x00BBGGRR，无 alpha）。
/// Win11 22H2 之前会返回失败，调用方自行降级到暗色/系统色。
pub fn setCaptionColor(hwnd: HWND, r: u8, g: u8, b: u8) bool {
    const c: u32 = @as(u32, r) | (@as(u32, g) << 8) | (@as(u32, b) << 16);
    return DwmSetWindowAttribute(hwnd, DWMWA_CAPTION_COLOR, &c, @sizeOf(u32)) == 0;
}

pub const WM_CREATE: u32 = 0x0001;
pub const WM_DESTROY: u32 = 0x0002;
pub const WM_SIZE: u32 = 0x0005;
/// 失去焦点：弹着的浮层要收起来（系统菜单也是这个行为）
pub const WM_KILLFOCUS: u32 = 0x0008;
/// 拿回焦点：编辑态下把光标闪烁的计时器重新挂上
pub const WM_SETFOCUS: u32 = 0x0007;
pub const SIZE_MINIMIZED: usize = 1;
pub const SIZE_MAXIMIZED: usize = 2;
pub const WM_PAINT: u32 = 0x000F;
pub const WM_CLOSE: u32 = 0x0010;
pub const WM_ERASEBKGND: u32 = 0x0014;
pub const WM_KEYDOWN: u32 = 0x0100;
/// 已翻译好的字符（输入法提交、普通按键都走这里）
pub const WM_CHAR: u32 = 0x0102;
pub const WM_MOUSEMOVE: u32 = 0x0200;
pub const WM_LBUTTONDOWN: u32 = 0x0201;
pub const WM_LBUTTONDBLCLK: u32 = 0x0203;
pub const WM_LBUTTONUP: u32 = 0x0202;
/// 鼠标捕获易手（含"按下后拖到别的窗口松手"）：本窗口从此收不到那一对 UP
pub const WM_CAPTURECHANGED: u32 = 0x0215;
/// 右键：只用来弹上下文菜单，没有其他拖拽语义
pub const WM_RBUTTONDOWN: u32 = 0x0204;
pub const WM_RBUTTONUP: u32 = 0x0205;
pub const WM_MOUSEWHEEL: u32 = 0x020A;
pub const WM_MOUSELEAVE: u32 = 0x02A3;
pub const WM_GETMINMAXINFO: u32 = 0x0024;
pub const WM_DPICHANGED: u32 = 0x02E0;
/// 拖动/缩放窗口结束。用来收尾 resize 期间攒下的整屏同步（坑 51）
pub const WM_EXITSIZEMOVE: u32 = 0x0232;
/// 自绘标题栏的两个命门：NCCALCSIZE 决定客户区有多大，NCHITTEST 决定边和可拖动区
pub const WM_NCCALCSIZE: u32 = 0x0083;
pub const WM_NCHITTEST: u32 = 0x0084;

/// 系统设置变了（lParam 是设置名，宽字符；0 = 一批都变了）。
/// 关心的两个值：`ImmersiveColorSet`（应用外观深浅）、`WindowMetrics`（非客户区度量/字体）。
pub const WM_SETTINGCHANGE: u32 = 0x001A;
/// 主题换了（换主题包、深浅切换都会发）
pub const WM_THEMECHANGED: u32 = 0x031A;
/// 系统颜色（3D 面板、窗口底色那一套）变了
pub const WM_SYSCOLORCHANGE: u32 = 0x0015;
/// 系统字体（非客户区字体）变了
pub const WM_FONTCHANGE: u32 = 0x001D;

/// 命中测试返回值
pub const HTCLIENT: LRESULT = 1;
pub const HTCAPTION: LRESULT = 2;
pub const HTLEFT: LRESULT = 10;
pub const HTRIGHT: LRESULT = 11;
pub const HTTOP: LRESULT = 12;
pub const HTTOPLEFT: LRESULT = 13;
pub const HTTOPRIGHT: LRESULT = 14;
pub const HTBOTTOM: LRESULT = 15;
pub const HTBOTTOMLEFT: LRESULT = 16;
pub const HTBOTTOMRIGHT: LRESULT = 17;

pub const SM_CXSIZEFRAME: u32 = 32;
pub const SM_CYSIZEFRAME: u32 = 33;
/// Windows 的"隐形边框"：可拉伸边缘在窗口矩形外面还有这么厚一层
pub const SM_CXPADDEDBORDER: u32 = 92;

pub const NCCALCSIZE_PARAMS = extern struct {
    /// [0] = 建议的客户区矩形（进出都用它）
    rgrc: [3]RECT,
    /// WINDOWPOS*（不关心）
    lppos: ?*anyopaque,
};

pub const MINMAXINFO = extern struct {
    pt_reserved: POINT,
    pt_max_size: POINT,
    pt_max_pos: POINT,
    pt_min_track: POINT,
    pt_max_track: POINT,
};

pub extern "user32" fn GetWindowRect(HWND, *RECT) callconv(.winapi) i32;
/// 高位字节是"此刻按下"（0x80 置位）。文本框用它取 shift / ctrl 修饰键。
pub extern "user32" fn GetKeyState(i32) callconv(.winapi) i16;
/// 当前线程最近取出的那条消息被"投递"的系统时刻（毫秒，可回绕）。
/// 合成消息在这里会给 0 或与前后条不连续，判"点击是不是真的"就靠它。
pub extern "user32" fn GetMessageTime() callconv(.winapi) i32;
pub extern "user32" fn GetCursorPos(*POINT) callconv(.winapi) i32;
pub extern "user32" fn ScreenToClient(HWND, *POINT) callconv(.winapi) i32;
pub extern "user32" fn ClientToScreen(HWND, *POINT) callconv(.winapi) i32;
pub extern "user32" fn IsZoomed(HWND) callconv(.winapi) i32;
pub extern "user32" fn GetSystemMetrics(i32) callconv(.winapi) i32;
pub extern "user32" fn GetSystemMetricsForDpi(i32, u32) callconv(.winapi) i32;
/// 主屏「工作区」：扣掉任务栏、去掉屏幕外的部分。窗口初始定位一律以它为准，
/// 用 SM_CXSCREEN 会让窗口压到任务栏底下。
pub const SPI_GETWORKAREA: u32 = 0x0030;
pub extern "user32" fn SystemParametersInfoW(u32, u32, ?*anyopaque, u32) callconv(.winapi) i32;

/// 主屏工作区（像素）。取不到就退回整屏。
pub fn primaryWorkArea() RECT {
    var r: RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    if (SystemParametersInfoW(SPI_GETWORKAREA, 0, &r, 0) == 0) {
        r = .{ .left = 0, .top = 0, .right = GetSystemMetrics(0), .bottom = GetSystemMetrics(1) };
    }
    if (r.right <= r.left or r.bottom <= r.top) {
        r = .{ .left = 0, .top = 0, .right = GetSystemMetrics(0), .bottom = GetSystemMetrics(1) };
    }
    return r;
}
/// 多显示器：找"离这个点最近的显示器"。`MONITOR_DEFAULTTONEAREST` 保证永远有结果
/// （点落在屏幕外也能拿到边上的那块屏）。
pub const MONITOR_DEFAULTTONEAREST: u32 = 0x2;
const MONITORINFO = extern struct {
    cb_size: u32 = @sizeOf(MONITORINFO),
    rc_monitor: RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },
    rc_work: RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },
    flags: u32 = 0,
};
pub extern "user32" fn MonitorFromPoint(pt: POINT, flags: u32) callconv(.winapi) ?*anyopaque;
pub extern "user32" fn MonitorFromWindow(hwnd: HWND, flags: u32) callconv(.winapi) ?*anyopaque;
pub extern "user32" fn GetMonitorInfoW(mon: ?*anyopaque, info: *MONITORINFO) callconv(.winapi) i32;

/// 某一块屏的工作区（扣掉任务栏）。`x/y` 是屏幕坐标，实际取的是"这个点落在的那块屏"；
/// 点在任何屏之外时取最近的那块。取不到就退回主屏工作区。
pub fn workAreaAt(x: i32, y: i32) RECT {
    const mon = MonitorFromPoint(.{ .x = x, .y = y }, MONITOR_DEFAULTTONEAREST);
    if (mon == null) return primaryWorkArea();
    var info = MONITORINFO{};
    if (GetMonitorInfoW(mon, &info) == 0) return primaryWorkArea();
    const r = info.rc_work;
    if (r.right <= r.left or r.bottom <= r.top) return primaryWorkArea();
    return r;
}

/// 窗口当前所在屏的工作区（弹浮层、摆子窗口时用这个，而不是主屏）。
pub fn workAreaFor(hwnd: HWND) RECT {
    const mon = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
    if (mon == null) return primaryWorkArea();
    var info = MONITORINFO{};
    if (GetMonitorInfoW(mon, &info) == 0) return primaryWorkArea();
    const r = info.rc_work;
    if (r.right <= r.left or r.bottom <= r.top) return primaryWorkArea();
    return r;
}

/// 把"上次记住的窗口矩形"夹回某块屏的工作区里（纯函数，方便单测）。
///
/// 规则和 Go 版一致，并且这是换显示器/改分辨率之后**唯一**能保证窗口不被丢到屏外的地方：
/// 尺寸不超过工作区、位置必须留出 `keep_w × keep_h` 的可抓握区域在屏内。
/// 返回值里 `resized` 表示尺寸被改过（调用方可以据此决定要不要发一帧）。
pub const Clamped = struct { x: i32, y: i32, w: i32, h: i32, resized: bool };

pub fn clampToWorkArea(x: i32, y: i32, w: i32, h: i32, wa: RECT, min_w: i32, min_h: i32, keep_w: i32, keep_h: i32) Clamped {
    const wa_w = wa.right - wa.left;
    const wa_h = wa.bottom - wa.top;
    var cw = w;
    var ch = h;
    if (min_w > 0 and cw < min_w) cw = min_w;
    if (min_h > 0 and ch < min_h) ch = min_h;
    if (wa_w > 0 and cw > wa_w) cw = wa_w;
    if (wa_h > 0 and ch > wa_h) ch = wa_h;
    const resized = (cw != w or ch != h);

    // 水平：窗口左边不能跑到 wa.left 右边之外，同时至少留 keep_w 在屏内
    var cx = x;
    const kw = @min(keep_w, cw);
    if (cx + kw < wa.left) cx = wa.left;
    if (cx > wa.right - kw) cx = wa.right - kw;
    var cy = y;
    const kh = @min(keep_h, ch);
    if (cy + kh < wa.top) cy = wa.top;
    if (cy > wa.bottom - kh) cy = wa.bottom - kh;
    return .{ .x = cx, .y = cy, .w = cw, .h = ch, .resized = resized };
}

test "窗口矩形夹进工作区：屏外/超大/最小值都兜住" {
    const wa = RECT{ .left = 1920, .top = 0, .right = 3840, .bottom = 1080 };
    // 完全跑到左边屏之外 → 拉回来，左边贴住工作区左边
    {
        const r = clampToWorkArea(-500, -300, 1100, 720, wa, 760, 480, 120, 40);
        try std.testing.expectEqual(@as(i32, 1920), r.x);
        try std.testing.expectEqual(@as(i32, 0), r.y);
    }
    // 比工作区大 → 尺寸被夹
    {
        const r = clampToWorkArea(2000, 100, 5000, 4000, wa, 760, 480, 120, 40);
        try std.testing.expectEqual(@as(i32, 1920), r.w);
        try std.testing.expectEqual(@as(i32, 1080), r.h);
        try std.testing.expect(r.resized);
    }
    // 比最小值小 → 抬到最小值，且不算 resized（同一个表达式里两件事都要对）
    {
        const r = clampToWorkArea(2000, 100, 100, 100, wa, 760, 480, 120, 40);
        try std.testing.expectEqual(@as(i32, 760), r.w);
        try std.testing.expectEqual(@as(i32, 480), r.h);
    }
    // 合法的矩形原样返回
    {
        const r = clampToWorkArea(2100, 200, 1100, 720, wa, 760, 480, 120, 40);
        try std.testing.expectEqual(@as(i32, 2100), r.x);
        try std.testing.expectEqual(@as(i32, 200), r.y);
        try std.testing.expect(!r.resized);
    }
}

pub extern "user32" fn PostMessageW(HWND, u32, WPARAM, LPARAM) callconv(.winapi) i32;
pub extern "user32" fn SendMessageW(HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT;

pub const SW_MINIMIZE: i32 = 6;
pub const SW_MAXIMIZE: i32 = 3;
pub const SW_RESTORE: i32 = 9;

/// 最大化时窗口矩形比工作区四边各多出「可拉伸边框 + 隐形边框」，
/// 客户区吃满时内容会被切掉这几十像素，得把这层退回给系统。
pub fn frameInset(hwnd: HWND) i32 {
    return frameInsetForDpi(GetDpiForWindow(hwnd));
}

pub fn frameInsetForDpi(dpi: u32) i32 {
    const cx: i32 = GetSystemMetricsForDpi(@intCast(SM_CXSIZEFRAME), dpi);
    const pad: i32 = GetSystemMetricsForDpi(@intCast(SM_CXPADDEDBORDER), dpi);
    return cx + pad;
}

/// 建窗**之前**能拿到的缩放：按系统 DPI 算。
/// 窗口还没建出来时 `GetDpiForWindow` 无从下手，而初始尺寸必须先乘一个缩放，
/// 否则 125% 桌面上产品写的 1184 逻辑像素只会得到 1184 物理（看起来小一圈）。
/// 多屏不同缩放时这里可能与最终窗口所在屏不一致，所以 `App.create` 建完窗会按
/// `Window.dpiScale()` 复核一次尺寸，这里只是个足够好的起点。
pub fn systemDpiScale() f32 {
    const d = GetDpiForSystem();
    if (d == 0) return 1.0;
    return @as(f32, @floatFromInt(d)) / 96.0;
}

pub const WS_OVERLAPPEDWINDOW: u32 = 0x00CF0000;
pub const SW_SHOW: i32 = 5;
pub const IDC_ARROW: u32 = 32512;
pub const PM_REMOVE: u32 = 0x0001;
pub const DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2: isize = -4;

/// 进程级 Per-Monitor V2 DPI 感知。必须在创建窗口前调用。
pub fn enableDpiAwareness() void {
    _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
}

pub fn utf8ToW(allocator: std.mem.Allocator, s: []const u8) ![:0]u16 {
    const buf = try allocator.alloc(u16, s.len + 1);
    const n = try std.unicode.utf8ToUtf16Le(buf[0..s.len], s);
    buf[n] = 0;
    return buf[0..n :0];
}

/// `utf8ToW` 的对称释放：返回切片长度不含结尾 0，真实分配是 `len + 1` 个 u16。
pub fn freeW(allocator: std.mem.Allocator, w: [:0]u16) void {
    allocator.free(w.ptr[0 .. w.len + 1]);
}

pub const Window = struct {
    hwnd: HWND,

    pub fn create(
        allocator: std.mem.Allocator,
        class_name: []const u8,
        title: []const u8,
        width: i32,
        height: i32,
        placement: ?RECT,
        proc: WndProc,
    ) !Window {
        const cls = try utf8ToW(allocator, class_name);
        defer freeW(allocator, cls);
        const cap = try utf8ToW(allocator, title);
        defer freeW(allocator, cap);
        const inst = GetModuleHandleW(null);

        const wc: WNDCLASSEXW = .{
            .cb_size = @sizeOf(WNDCLASSEXW),
            // CS_DBLCLKS：没有它系统根本不会发 WM_LBUTTONDBLCLK，
            // 双击选词/三击选行就永远收不到（默认 style=0 时确实没有）
            .style = 0x0008,
            .lpfn_wndproc = proc,
            .cb_cls_extra = 0,
            .cb_wnd_extra = 0,
            .h_instance = inst,
            .h_icon = null,
            .h_cursor = LoadCursorW(null, IDC_ARROW),
            .hbr_background = null,
            .lpsz_menu_name = null,
            .lpsz_class_name = cls.ptr,
            .h_icon_sm = null,
        };
        _ = RegisterClassExW(&wc);

        const wx: i32 = if (placement) |p| p.left else 100;
        const wy: i32 = if (placement) |p| p.top else 100;
        const ww: i32 = if (placement) |p| p.right else width;
        const wh: i32 = if (placement) |p| p.bottom else height;

        const hwnd = CreateWindowExW(
            0,
            cls.ptr,
            cap.ptr,
            WS_OVERLAPPEDWINDOW,
            wx,
            wy,
            ww,
            wh,
            null,
            null,
            inst,
            null,
        ) orelse return error.CreateWindowFailed;

        _ = bindIme(hwnd);

        return .{ .hwnd = hwnd };
    }

    pub fn show(self: Window) void {
        _ = ShowWindow(self.hwnd, SW_SHOW);
        _ = UpdateWindow(self.hwnd);
    }

    pub fn clientSize(self: Window) [2]u32 {
        var r: RECT = undefined;
        _ = GetClientRect(self.hwnd, &r);
        return .{ @intCast(@max(1, r.right - r.left)), @intCast(@max(1, r.bottom - r.top)) };
    }

    pub fn dpiScale(self: Window) f32 {
        const d = GetDpiForWindow(self.hwnd);
        if (d == 0) return 1.0;
        return @as(f32, @floatFromInt(d)) / 96.0;
    }

    pub fn dpi(self: Window) u32 {
        const d = GetDpiForWindow(self.hwnd);
        return if (d == 0) 96 else d;
    }

    pub fn isMaximized(self: Window) bool {
        return IsZoomed(self.hwnd) != 0;
    }

    pub fn minimize(self: Window) void {
        _ = ShowWindow(self.hwnd, SW_MINIMIZE);
    }

    /// 最大化 ↔ 还原
    pub fn toggleMaximize(self: Window) void {
        _ = ShowWindow(self.hwnd, if (IsZoomed(self.hwnd) != 0) SW_RESTORE else SW_MAXIMIZE);
    }

    /// 走 WM_CLOSE，让关闭流程和点系统标题栏的 × 完全一致
    pub fn close(self: Window) void {
        _ = PostMessageW(self.hwnd, WM_CLOSE, 0, 0);
    }

    pub fn moveResize(self: Window, x: i32, y: i32, w: i32, h: i32) void {
        _ = SetWindowPos(self.hwnd, null, x, y, w, h, 0x0004); // SWP_NOZORDER
    }

    pub fn invalidate(self: Window) void {
        _ = InvalidateRect(self.hwnd, null, 0);
    }
};

pub extern "kernel32" fn QueryPerformanceCounter(*i64) callconv(.winapi) i32;
pub extern "kernel32" fn QueryPerformanceFrequency(*i64) callconv(.winapi) i32;
pub extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(.winapi) i32;
pub extern "ole32" fn CoUninitialize() callconv(.winapi) void;
pub extern "ole32" fn OleInitialize(?*anyopaque) callconv(.winapi) i32;
pub extern "ole32" fn OleUninitialize() callconv(.winapi) void;
pub const COINIT_APARTMENTTHREADED: u32 = 0x2;
pub extern "kernel32" fn GetEnvironmentVariableW(
    lpName: [*:0]const u16,
    lpBuffer: [*]u16,
    nSize: u32,
) callconv(.winapi) u32;

pub extern "kernel32" fn GetUserDefaultUILanguage() callconv(.winapi) u16;

pub const LANG_CHINESE: u16 = 0x04;

/// 系统界面语言的主语言 ID（`GetUserDefaultUILanguage()` 的低 10 位）。
/// 自带示例用它决定首次启动的文案语言：中文 Windows 出中文，其余出英文。
pub fn uiLanguagePrimary() u16 {
    return GetUserDefaultUILanguage() & 0x03ff;
}

pub fn uiLanguageIsChinese() bool {
    return uiLanguagePrimary() == LANG_CHINESE;
}

var qpc_freq: i64 = 0;

/// 单调纳秒时钟（QueryPerformanceCounter）。只用来量分段耗时，不进热路径的关键判断
pub fn nowNs() u64 {
    var c: i64 = 0;
    _ = QueryPerformanceCounter(&c);
    if (qpc_freq == 0) _ = QueryPerformanceFrequency(&qpc_freq);
    if (qpc_freq <= 0) return 0;
    return @intCast(@divTrunc(@as(u128, @intCast(c)) * 1_000_000_000, @as(u128, @intCast(qpc_freq))));
}

extern "kernel32" fn GetCurrentThread() callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetThreadTimes(t: ?*anyopaque, ct: *i64, et: *i64, kt: *i64, ut: *i64) callconv(.winapi) i32;

/// 本线程累计 CPU 时间（纳秒，内核 + 用户）。只用来做「真算」与「在等」的区分：
/// QPC 走的是墙钟，机器被别的进程占满时会把几微秒的活量成毫秒，拿它当结论会误判。
/// 注意 Windows 只在时钟中断（默认 15.6 ms）更新这个计数，单次调用粒度粗，
/// 要几百次调用累加才有意义。
pub fn threadCpuNs() u64 {
    var ct: i64 = 0;
    var et: i64 = 0;
    var kt: i64 = 0;
    var ut: i64 = 0;
    if (GetThreadTimes(GetCurrentThread(), &ct, &et, &kt, &ut) == 0) return 0;
    const t = kt + ut;
    if (t <= 0) return 0;
    return @intCast(t * 100);
}
