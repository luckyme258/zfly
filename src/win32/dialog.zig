//! 原生文件对话框（打开 / 保存）。
//!
//! 两条路：
//! 1. **新式**（默认）——`IFileDialog`（COM）。Win10/11 上是系统当前的资源管理器式对话框：
//!    能选目录（`FOS_PICKFOLDERS`）、能在深色应用里跟着变深、能设默认扩展名与过滤器。
//!    代价是要 `CoInitializeEx` 一次、要自己摆 COM 虚表。
//! 2. **经典**（`Opts.legacy`）——`comdlg32` 的 Get{Open,Save}FileNameW。一处声明就能跑，
//!    但样式停在老样貌，也不认深色。COM 起不来时自动退到这条路。
//!
//! 约定：进出都是 UTF-8（框架内部一律 UTF-8），宽度转换在这个文件里一次做完，
//! 不给调用方留 UTF-16 的尾巴。

const std = @import("std");
const windows = std.os.windows;

const HWND = windows.HWND;
const BOOL = windows.BOOL;

const OPENFILENAMEW = extern struct {
    l_struct_size: u32,
    hwnd_owner: ?HWND,
    h_instance: ?windows.HINSTANCE,
    filter: ?[*]const u16,
    custom_filter: ?[*]u16,
    max_custom_filter: u32,
    filter_index: u32,
    file: [*]u16,
    max_file: u32,
    file_title: ?[*]u16,
    max_file_title: u32,
    initial_dir: ?[*]const u16,
    title: ?[*]const u16,
    flags: u32,
    file_offset: u16,
    file_extension: u16,
    def_ext: ?[*]const u16,
    cust_data: windows.LPARAM,
    hook: ?*const anyopaque,
    template_name: ?[*]const u16,
    reserved: ?*anyopaque,
    reserved2: u32,
    flags_ex: u32,
};

extern "comdlg32" fn GetOpenFileNameW(*OPENFILENAMEW) callconv(.winapi) BOOL;
extern "comdlg32" fn GetSaveFileNameW(*OPENFILENAMEW) callconv(.winapi) BOOL;

pub const Kind = enum { open, save };

/// 过滤器的一项："图片 (*.png)" / "*.png;*.jpg"。
/// 传进来的两段都是 UTF-8；`pattern` 用 ";" 分隔多个通配（就是 Win32 的写法，不用自己拆）。
pub const Filter = struct { name: []const u8, pattern: []const u8 };

const OFN_OVERWRITEPROMPT: u32 = 0x0000_0002;
const OFN_NOCHANGEDIR: u32 = 0x0000_0008;
const OFN_PATHMUSTEXIST: u32 = 0x0000_0800;
const OFN_FILEMUSTEXIST: u32 = 0x0000_1000;
const OFN_EXPLORER: u32 = 0x0008_0000;

/// 弹一个模态对话框。用户取消返回 null。
///
/// `out` 是调用方给的 UTF-8 缓冲（建议 512 字节以上）；`initial` 是预填的文件名/目录，
/// 空串 = 不预填。`def_ext` 不带点也行（"txt" 与 ".txt" 都接受）。
pub fn pick(
    out: []u8,
    hwnd: ?*anyopaque,
    kind: Kind,
    title: []const u8,
    filters: []const Filter,
    initial: []const u8,
    def_ext: []const u8,
) ?[]const u8 {
    if (out.len == 0) return null;

    // 三块 UTF-16：过滤器、标题、初始名 / 默认扩展名
    var filt_buf: [1024]u16 = undefined;
    var fn_: usize = 0;
    for (filters) |f| {
        // 每一项 = "名字" NUL "通配" NUL；分隔的 NUL 必须真写进去
        // （只把指针往前挪一格会留下未初始化内存，对话框里会显示成一串乱码）
        fn_ += putUtf16(filt_buf[fn_..], f.name);
        filt_buf[fn_] = 0;
        fn_ += 1;
        fn_ += putUtf16(filt_buf[fn_..], f.pattern);
        filt_buf[fn_] = 0;
        fn_ += 1;
        if (fn_ + 2 >= filt_buf.len) break;
    }
    filt_buf[fn_] = 0;
    fn_ += 1;
    filt_buf[fn_] = 0; // 双 NUL 收尾
    fn_ += 1;

    var title_buf: [256]u16 = undefined;
    const title_n = putUtf16(&title_buf, title);
    title_buf[title_n] = 0;

    var init_buf: [512]u16 = undefined;
    var init_n: usize = 0;
    if (initial.len > 0) {
        init_n = putUtf16(&init_buf, initial);
        init_buf[init_n] = 0;
    }

    var ext_buf: [32]u16 = undefined;
    var ext_n: usize = 0;
    if (def_ext.len > 0) {
        ext_n = putUtf16(&ext_buf, if (def_ext[0] == '.') def_ext[1..] else def_ext);
        ext_buf[ext_n] = 0;
    }

    var file_buf: [1024]u16 = @splat(0);
    if (init_n > 0) @memcpy(file_buf[0..init_n], init_buf[0..init_n]);

    var ofn: OPENFILENAMEW = .{
        .l_struct_size = @sizeOf(OPENFILENAMEW),
        .hwnd_owner = @ptrCast(hwnd),
        .h_instance = null,
        .filter = if (fn_ > 2) &filt_buf else null,
        .custom_filter = null,
        .max_custom_filter = 0,
        .filter_index = 1,
        .file = &file_buf,
        .max_file = file_buf.len,
        .file_title = null,
        .max_file_title = 0,
        .initial_dir = null,
        .title = if (title_n > 0) &title_buf else null,
        .flags = OFN_EXPLORER | OFN_NOCHANGEDIR | OFN_PATHMUSTEXIST |
            (if (kind == .open) OFN_FILEMUSTEXIST else OFN_OVERWRITEPROMPT),
        .file_offset = 0,
        .file_extension = 0,
        .def_ext = if (ext_n > 0) &ext_buf else null,
        .cust_data = 0,
        .hook = null,
        .template_name = null,
        .reserved = null,
        .reserved2 = 0,
        .flags_ex = 0,
    };

    const ok = switch (kind) {
        .open => GetOpenFileNameW(&ofn),
        .save => GetSaveFileNameW(&ofn),
    };
    if (ok == .FALSE) return null;

    // 用户可能选了超长路径（对话框能出 > MAX_PATH 的名字），装不下就当取消
    const n = std.unicode.utf16LeToUtf8(out, std.mem.sliceTo(&file_buf, 0)) catch return null;
    return out[0..n];
}

/// 写一串 UTF-8 到 u16 缓冲，返回写进去的个数（放不下就截断，不报错：
/// 过滤器/标题这类文案截断不致命）。**不**在末尾补 NUL。
fn putUtf16(dst: []u16, s: []const u8) usize {
    var n: usize = 0;
    var it = std.unicode.Utf8View.init(s) catch return 0;
    var cp = it.iterator();
    while (cp.nextCodepoint()) |c| {
        if (n + 2 >= dst.len) break;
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

// ---------------------------------------------------------------------------
// 新式对话框：IFileDialog（COM）
// ---------------------------------------------------------------------------

/// 弹对话框的开关。
pub const Opts = struct {
    /// 选目录而不是选文件（只在 `.open` 下有意义）。
    folder: bool = false,
    /// 跟随应用的深色外观。走 uxtheme 的未文档化序号 135（Win10 1903+）；
    /// 调不到就当没设，不影响对话框本身。
    dark: bool = false,
    /// 强制走经典 `comdlg32`（老样貌）。
    legacy: bool = false,
};

/// 弹一个模态对话框。默认走新式 `IFileDialog`；COM 起不来才退经典。
/// 用户取消返回 null（**不会**再弹一次老的）。
pub fn pickEx(
    out: []u8,
    hwnd: ?*anyopaque,
    kind: Kind,
    title: []const u8,
    filters: []const Filter,
    initial: []const u8,
    def_ext: []const u8,
    opts: Opts,
) ?[]const u8 {
    if (out.len == 0) return null;
    if (opts.legacy or !comReady()) return pick(out, hwnd, kind, title, filters, initial, def_ext);
    if (opts.dark) applyDark();
    switch (pickModern(out, hwnd, kind, title, filters, initial, def_ext, opts)) {
        .path => |p| return p,
        .canceled => return null,
        // 新式起来但中途出岔（没有结果项、拿不到文件系统路径…）→ 退经典再问一次。
        // 「用户按了取消」不会走到这里，所以不会出现取消后又被弹一次的情况。
        .failed => return pick(out, hwnd, kind, title, filters, initial, def_ext),
    }
}

const Res = union(enum) { path: []const u8, canceled: void, failed: void };

const HRESULT = i32;
const COMDLG_FILTERSPEC = extern struct {
    psz_name: [*:0]const u16,
    psz_spec: [*:0]const u16,
};

const CLSContext = struct {
    const INPROC_SERVER: u32 = 1;
};
const COINIT_APARTMENTTHREADED: u32 = 0x2;

// Win32 的 FOS_* 位
const FOS_OVERWRITEPROMPT: u32 = 0x0000_0002;
const FOS_NOCHANGEDIR: u32 = 0x0000_0008;
const FOS_PICKFOLDERS: u32 = 0x0000_0020;
const FOS_FORCEFILESYSTEM: u32 = 0x0000_0040;
const FOS_PATHMUSTEXIST: u32 = 0x0000_0800;
const FOS_FILEMUSTEXIST: u32 = 0x0000_1000;

const SIGDN_FILESYSPATH: u32 = 0x8005_8000;

const CLSID_FileOpenDialog = windows.GUID{
    .Data1 = 0xDC1C5A9C,
    .Data2 = 0xE88A,
    .Data3 = 0x4DDE,
    .Data4 = .{ 0xA5, 0xA1, 0x60, 0xF8, 0x2A, 0x20, 0xAE, 0xF7 },
};
const CLSID_FileSaveDialog = windows.GUID{
    .Data1 = 0xC0B4E2F3,
    .Data2 = 0xBA21,
    .Data3 = 0x4773,
    .Data4 = .{ 0x8D, 0xBA, 0x33, 0x5E, 0xC9, 0x46, 0xEB, 0x8B },
};
const IID_IFileDialog = windows.GUID{
    .Data1 = 0x42F85136,
    .Data2 = 0xDB7E,
    .Data3 = 0x439C,
    .Data4 = .{ 0x85, 0xF1, 0xE4, 0x07, 0x5D, 0x13, 0x5F, 0xC8 },
};

/// IFileDialog 的虚表，**顺序不能动**（COM 靠槽位号找函数）。
/// 这里只列到 SetFilter（第 27 槽）；`IFileOpenDialog` 的 GetResults 在它后面，
/// 这一版只做单选，用不到。
const IFileDialogVtbl = extern struct {
    QueryInterface: *const fn (*anyopaque, *const windows.GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*anyopaque) callconv(.winapi) u32,
    Release: *const fn (*anyopaque) callconv(.winapi) u32,
    Show: *const fn (*anyopaque, ?HWND) callconv(.winapi) HRESULT,
    SetFileTypes: *const fn (*anyopaque, u32, [*]const COMDLG_FILTERSPEC) callconv(.winapi) HRESULT,
    SetFileTypeIndex: *const fn (*anyopaque, u32) callconv(.winapi) HRESULT,
    GetFileTypeIndex: *const fn (*anyopaque, *u32) callconv(.winapi) HRESULT,
    Advise: *const fn (*anyopaque, ?*anyopaque, *u32) callconv(.winapi) HRESULT,
    Unadvise: *const fn (*anyopaque, u32) callconv(.winapi) HRESULT,
    SetOptions: *const fn (*anyopaque, u32) callconv(.winapi) HRESULT,
    GetOptions: *const fn (*anyopaque, *u32) callconv(.winapi) HRESULT,
    SetDefaultFolder: *const fn (*anyopaque, ?*anyopaque) callconv(.winapi) HRESULT,
    SetFolder: *const fn (*anyopaque, ?*anyopaque) callconv(.winapi) HRESULT,
    GetFolder: *const fn (*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT,
    GetCurrentSelection: *const fn (*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT,
    SetFileName: *const fn (*anyopaque, [*:0]const u16) callconv(.winapi) HRESULT,
    GetFileName: *const fn (*anyopaque, *?[*:0]const u16) callconv(.winapi) HRESULT,
    SetTitle: *const fn (*anyopaque, [*:0]const u16) callconv(.winapi) HRESULT,
    SetOkButtonLabel: *const fn (*anyopaque, [*:0]const u16) callconv(.winapi) HRESULT,
    SetFileNameLabel: *const fn (*anyopaque, [*:0]const u16) callconv(.winapi) HRESULT,
    GetResult: *const fn (*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT,
    AddPlace: *const fn (*anyopaque, ?*anyopaque, u32) callconv(.winapi) HRESULT,
    SetDefaultExtension: *const fn (*anyopaque, [*:0]const u16) callconv(.winapi) HRESULT,
    Close: *const fn (*anyopaque, HRESULT) callconv(.winapi) HRESULT,
    SetClientGuid: *const fn (*anyopaque, *const windows.GUID) callconv(.winapi) HRESULT,
    ClearClientData: *const fn (*anyopaque) callconv(.winapi) HRESULT,
    SetFilter: *const fn (*anyopaque, ?*anyopaque) callconv(.winapi) HRESULT,
};

const IShellItemVtbl = extern struct {
    QueryInterface: *const fn (*anyopaque, *const windows.GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*anyopaque) callconv(.winapi) u32,
    Release: *const fn (*anyopaque) callconv(.winapi) u32,
    BindToHandler: *const fn (*anyopaque, ?*anyopaque, *const windows.GUID, *const windows.GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    GetParent: *const fn (*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT,
    GetDisplayName: *const fn (*anyopaque, u32, *?[*:0]u16) callconv(.winapi) HRESULT,
    GetAttributes: *const fn (*anyopaque, u32, *u32) callconv(.winapi) HRESULT,
    Compare: *const fn (*anyopaque, ?*anyopaque, u32, *i32) callconv(.winapi) HRESULT,
};

extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(.winapi) HRESULT;
extern "ole32" fn CoCreateInstance(*const windows.GUID, ?*anyopaque, u32, *const windows.GUID, *?*anyopaque) callconv(.winapi) HRESULT;
extern "ole32" fn CoTaskMemFree(?*anyopaque) callconv(.winapi) void;
extern "kernel32" fn LoadLibraryW([*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcAddress(*anyopaque, [*:0]const u8) callconv(.winapi) ?*const anyopaque;

fn vtab(p: *anyopaque) *const IFileDialogVtbl {
    const pp: *const *const IFileDialogVtbl = @ptrCast(@alignCast(p));
    return pp.*;
}

fn itemVtab(p: *anyopaque) *const IShellItemVtbl {
    const pp: *const *const IShellItemVtbl = @ptrCast(@alignCast(p));
    return pp.*;
}

/// 0 = 还没试，1 = 可用，2 = 不可用
var com_state: u8 = 0;

/// 每个进程试一次 `CoInitializeEx`。已经是 STA（S_OK / S_FALSE）或已被别人弄成 MTA
/// （RPC_E_CHANGED_MODE）都当作可用——后者系统会自己兜住。
fn comReady() bool {
    if (com_state != 0) return com_state == 1;
    const hr = CoInitializeEx(null, COINIT_APARTMENTTHREADED);
    const ok = hr == 0 or hr == 1 or @as(u32, @bitCast(hr)) == 0x8001_0106;
    com_state = if (ok) 1 else 2;
    return ok;
}

var dark_tried: bool = false;

/// 让系统对话框跟随应用的深色外观。uxtheme 序号 135 = `SetPreferredAppMode`，
/// 只有 Win10 1903+ 有；拿不到就静默放弃（对话框仍然是浅色，功能不受影响）。
fn applyDark() void {
    if (dark_tried) return;
    dark_tried = true;
    const name = [_:0]u16{ 'u', 'x', 't', 'h', 'e', 'm', 'e', '.', 'd', 'l', 'l' };
    const h = LoadLibraryW(&name) orelse return;
    const f = GetProcAddress(h, @ptrFromInt(135)) orelse return;
    const set_mode: *const fn (i32) callconv(.winapi) i32 = @ptrCast(@alignCast(f));
    _ = set_mode(2); // 2 = ForceDark
}

/// 把 `filters` 拼成 Win32 的两块：一块 u16 存全部 "名字\0通配\0"，
/// 一张 `COMDLG_FILTERSPEC` 表指进去。返回填了几项。
fn buildTypes(
    text_buf: []u16,
    specs: []COMDLG_FILTERSPEC,
    filters: []const Filter,
) usize {
    var off: usize = 0;
    var n: usize = 0;
    for (filters) |f| {
        if (n >= specs.len or off + 8 >= text_buf.len) break;
        const name_off = off;
        off += putUtf16(text_buf[off..], f.name);
        text_buf[off] = 0;
        off += 1;
        const spec_off = off;
        off += putUtf16(text_buf[off..], f.pattern);
        text_buf[off] = 0;
        off += 1;
        specs[n] = .{
            .psz_name = @ptrCast(&text_buf[name_off]),
            .psz_spec = @ptrCast(&text_buf[spec_off]),
        };
        n += 1;
    }
    return n;
}

fn pickModern(
    out: []u8,
    hwnd: ?*anyopaque,
    kind: Kind,
    title: []const u8,
    filters: []const Filter,
    initial: []const u8,
    def_ext: []const u8,
    opts: Opts,
) Res {
    const clsid = if (kind == .save) CLSID_FileSaveDialog else CLSID_FileOpenDialog;
    var obj: ?*anyopaque = null;
    if (CoCreateInstance(&clsid, null, CLSContext.INPROC_SERVER, &IID_IFileDialog, &obj) != 0) return .failed;
    const p = obj orelse return .failed;
    const v = vtab(p);
    defer _ = v.Release(p);

    var text_buf: [1024]u16 = undefined;
    var specs: [16]COMDLG_FILTERSPEC = undefined;
    const n_specs = buildTypes(&text_buf, &specs, filters);
    if (n_specs > 0) _ = v.SetFileTypes(p, @intCast(n_specs), &specs);

    // 在系统默认选项上叠加，而不是覆盖（否则会把 FOS_NOCHANGEDIR 之类的默认值冲掉）
    var fo: u32 = 0;
    _ = v.GetOptions(p, &fo);
    fo |= FOS_FORCEFILESYSTEM | FOS_NOCHANGEDIR;
    if (opts.folder and kind == .open) {
        fo |= FOS_PICKFOLDERS;
    } else {
        fo |= FOS_PATHMUSTEXIST;
        fo |= if (kind == .save) FOS_OVERWRITEPROMPT else FOS_FILEMUSTEXIST;
    }
    _ = v.SetOptions(p, fo);

    var t_buf: [256]u16 = undefined;
    if (title.len > 0) {
        const tn = putUtf16(&t_buf, title);
        t_buf[tn] = 0;
        _ = v.SetTitle(p, @ptrCast(&t_buf));
    }
    var i_buf: [512]u16 = undefined;
    if (initial.len > 0) {
        const in = putUtf16(&i_buf, initial);
        i_buf[in] = 0;
        _ = v.SetFileName(p, @ptrCast(&i_buf));
    }
    var e_buf: [32]u16 = undefined;
    if (def_ext.len > 0 and kind == .save) {
        const en = putUtf16(&e_buf, if (def_ext[0] == '.') def_ext[1..] else def_ext);
        e_buf[en] = 0;
        _ = v.SetDefaultExtension(p, @ptrCast(&e_buf));
    }

    const hr = v.Show(p, @ptrCast(hwnd));
    if (hr != 0) {
        // HRESULT_FROM_WIN32(ERROR_CANCELLED = 1223) = 0x800704C7
        if (@as(u32, @bitCast(hr)) == 0x8007_04C7) return .canceled;
        std.debug.print("[dialog] IFileDialog 失败 hr=0x{X}，退回经典对话框\n", .{@as(u32, @bitCast(hr))});
        return .failed;
    }

    var item: ?*anyopaque = null;
    if (v.GetResult(p, &item) != 0) return .failed;
    const it = item orelse return .failed;
    const iv = itemVtab(it);
    defer _ = iv.Release(it);

    var wide: ?[*:0]u16 = null;
    if (iv.GetDisplayName(it, SIGDN_FILESYSPATH, &wide) != 0) return .failed;
    const w = wide orelse return .failed;
    defer CoTaskMemFree(@ptrCast(w));

    const n = std.unicode.utf16LeToUtf8(out, std.mem.sliceTo(w, 0)) catch return .failed;
    return .{ .path = out[0..n] };
}

test "dialog.buildTypes：过滤器拼成 名字\\0通配\\0 且互不重叠" {
    const fs = [_]Filter{
        .{ .name = "文本 (*.txt)", .pattern = "*.txt" },
        .{ .name = "所有文件", .pattern = "*.*" },
    };
    var text_buf: [256]u16 = undefined;
    var specs: [4]COMDLG_FILTERSPEC = undefined;
    const n = buildTypes(&text_buf, &specs, &fs);
    try std.testing.expectEqual(@as(usize, 2), n);

    // 逐字比对 UTF-16 内容（两边都是宽字符，别混用 UTF-8 的比对）
    const wide = struct {
        fn eq(actual: []const u16, want: []const u8) !void {
            var w: [64]u16 = undefined;
            var k: usize = 0;
            var it = (std.unicode.Utf8View.init(want) catch unreachable).iterator();
            while (it.nextCodepoint()) |c| {
                w[k] = @intCast(c);
                k += 1;
            }
            try std.testing.expectEqualSlices(u16, w[0..k], actual);
        }
    }.eq;
    try wide(std.mem.span(specs[0].psz_name), "文本 (*.txt)");
    try wide(std.mem.span(specs[0].psz_spec), "*.txt");
    try wide(std.mem.span(specs[1].psz_name), "所有文件");
    try wide(std.mem.span(specs[1].psz_spec), "*.*");
    // 第二条的名字必须排在第一条的通配之后（中间隔一个 NUL）
    const off0: [*]const u16 = specs[0].psz_spec;
    const off1: [*]const u16 = specs[1].psz_name;
    try std.testing.expect(@intFromPtr(off1) > @intFromPtr(off0));
}

test "dialog.putUtf16：中文与代理对都按 UTF-16 编码" {
    var buf: [16]u16 = undefined;
    const n = putUtf16(&buf, "图片");
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(@as(u16, 0x56FE), buf[0]);
    try std.testing.expectEqual(@as(u16, 0x7247), buf[1]);

    const m = putUtf16(&buf, "a😀");
    try std.testing.expectEqual(@as(usize, 3), m);
    try std.testing.expectEqual(@as(u16, 'a'), buf[0]);
    try std.testing.expect(buf[1] >= 0xD800 and buf[2] >= 0xDC00);
}
