//! libmpv 运行时加载（**扩展形态**）：把 libmpv-2.dll 当可选外挂接进 zfly，
//! 不静态链接、不随框架分发。dll 不在时 `Lib.open()` 返回 null，调用方退回
//! 外部进程模式（见同目录 `mpv.zig`）。
//!
//! 为什么做成扩展而不是内置：
//!   libmpv-2.dll 六十多兆，塞进来就破了"单文件 ~800 KB"的卖点。框架本身保持零依赖，
//!   想要"视频在 zfly 窗口里合成"（圆角、叠控件、单窗口）的用户，自己把 dll 放到
//!   exe 旁边，或者设 `ZFLY_LIBMPV_DLL` 指到别处即可。
//!
//! ABI 依据：mpv 源码树 include/mpv/{client,render,render_d3d11}.h。
//!   - render_d3d11.h（版权 2024）两个结构体各只有**一个指针字段**；
//!   - render.h 里 `MPV_RENDER_PARAM_D3D11_INIT_PARAMS = 21`、`..._D3D11_FBO = 22`、
//!     `..._RENDERER = 23`，参数数组固定以 type == 0 结尾。
//!
//! 线程约定（render_d3d11.h 原文）：D3D11 后端任何线程都能调 render 函数，
//! 但**别的线程不能同时用 immediate context**。所以本框架只在渲染线程（主线程）
//! 的每帧开头调 `renderFrame()`，mpv 自己的解码线程只回调通知，不碰 D3D。

const std = @import("std");

pub const mpv_handle = anyopaque;
pub const render_ctx = anyopaque;

// ---- 环境变量名 / 默认 dll 名 ----
pub const env_dll = "ZFLY_LIBMPV_DLL";
pub const default_dll = "libmpv-2.dll";

// ---- mpv_event ----
pub const MpvEvent = extern struct {
    event_id: c_int,
    /// 事件自己的错误码（0 = 没错误）。字段名不能叫 `error`（Zig 关键字）。
    err: c_int,
    reply_userdata: u64,
    data: ?*anyopaque,
};

pub const EVENT_NONE: c_int = 0;
pub const EVENT_SHUTDOWN: c_int = 1;
pub const EVENT_END_FILE: c_int = 7;
pub const EVENT_FILE_LOADED: c_int = 8;
pub const EVENT_PROPERTY_CHANGE: c_int = 22;

/// `mpv_event.data` 在 PROPERTY_CHANGE 时的真实类型。
/// 订阅过的属性一变 mpv 就推一次，比每帧 `get_property` 便宜得多——
/// 后者要跨线程拿 mpv 的 core lock，播放忙的时候一帧能堵几十毫秒。
pub const MpvEventProperty = extern struct {
    name: ?[*:0]const u8,
    format: c_int,
    /// 数值类型（DOUBLE/FLAG/INT64）指向内联存储，事件失效即作废，别留指针。
    data: ?*anyopaque,
};

// ---- mpv_format ----
pub const FORMAT_NONE: c_int = 0;
pub const FORMAT_STRING: c_int = 1;
pub const FORMAT_FLAG: c_int = 3;
pub const FORMAT_INT64: c_int = 4;
pub const FORMAT_DOUBLE: c_int = 5;

// ---- render API ----
pub const RenderParam = extern struct {
    type: c_int,
    data: ?*anyopaque,
};
pub const PARAM_INVALID: c_int = 0;
pub const PARAM_API_TYPE: c_int = 1;
pub const PARAM_D3D11_INIT_PARAMS: c_int = 21;
pub const PARAM_D3D11_FBO: c_int = 22;
pub const PARAM_RENDERER: c_int = 23;

pub const api_type_d3d11 = "d3d11";

pub const D3d11InitParams = extern struct {
    device: ?*anyopaque,
};
pub const D3d11Fbo = extern struct {
    tex: ?*anyopaque,
};

// ---- kernel32 ----
extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcAddress(mod: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn FreeLibrary(mod: *anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn GetEnvironmentVariableW(name: [*:0]const u16, buf: [*]u16, n: u32) callconv(.winapi) u32;

/// 动态解析出来的一组入口。字段名保持和 mpv 头文件同名，方便对着文档查。
pub const Lib = struct {
    mod: *anyopaque,

    create: *const fn () callconv(.c) ?*mpv_handle,
    initialize: *const fn (*mpv_handle) callconv(.c) c_int,
    terminate_destroy: *const fn (*mpv_handle) callconv(.c) void,
    set_option_string: *const fn (*mpv_handle, [*:0]const u8, [*:0]const u8) callconv(.c) c_int,
    command_string: *const fn (*mpv_handle, [*:0]const u8) callconv(.c) c_int,
    set_property_string: *const fn (*mpv_handle, [*:0]const u8, [*:0]const u8) callconv(.c) c_int,
    get_property_string: *const fn (*mpv_handle, [*:0]const u8) callconv(.c) ?[*:0]u8,
    get_property: *const fn (*mpv_handle, [*:0]const u8, c_int, ?*anyopaque) callconv(.c) c_int,
    observe_property: *const fn (*mpv_handle, u64, [*:0]const u8, c_int) callconv(.c) c_int,
    wait_event: *const fn (*mpv_handle, f64) callconv(.c) *MpvEvent,
    err_string: *const fn (c_int) callconv(.c) [*:0]const u8,
    free: *const fn (?*anyopaque) callconv(.c) void,

    render_create: *const fn (*?*render_ctx, *mpv_handle, [*]RenderParam) callconv(.c) c_int,
    render_set_update_callback: *const fn (*render_ctx, ?*const fn (?*anyopaque) callconv(.c) void, ?*anyopaque) callconv(.c) void,
    render_render: *const fn (*render_ctx, [*]RenderParam) callconv(.c) c_int,
    render_report_swap: *const fn (*render_ctx) callconv(.c) void,
    render_free: *const fn (*render_ctx) callconv(.c) void,

    /// 把错误码翻成可读文字（mpv 自带的那张表）。
    pub fn errStr(self: Lib, code: c_int) []const u8 {
        return std.mem.span(self.err_string(code));
    }

    pub fn unload(self: *Lib) void {
        _ = FreeLibrary(self.mod);
    }
};

fn symPtr(mod: *anyopaque, comptime name: [:0]const u8) ?*anyopaque {
    return GetProcAddress(mod, name.ptr);
}

fn sym(mod: *anyopaque, comptime name: [:0]const u8, comptime T: type) !T {
    const p = symPtr(mod, name) orelse return error.MissingSymbol;
    return @ptrCast(@alignCast(p));
}

fn toWide(path: []const u8, buf: []u16) ?[*:0]const u16 {
    if (path.len + 1 >= buf.len) return null;
    const n = std.unicode.utf8ToUtf16Le(buf[0 .. buf.len - 1], path) catch return null;
    buf[n] = 0;
    return @ptrCast(&buf[0]);
}

fn loadFrom(path: []const u8) ?*anyopaque {
    var wbuf: [1024]u16 = undefined;
    const wp = toWide(path, &wbuf) orelse return null;
    return LoadLibraryW(wp);
}

fn readEnvW(key: [*:0]const u16, out: []u8) ?[]const u8 {
    var wbuf: [1024]u16 = undefined;
    const n = GetEnvironmentVariableW(key, &wbuf, wbuf.len);
    if (n == 0 or n >= wbuf.len) return null;
    const bn = std.unicode.utf16LeToUtf8(out, wbuf[0..n]) catch return null;
    return out[0..bn];
}

/// 读环境变量成 UTF-8。消费方（demo / 产品层）不用再自己写宽字符转换那套。
pub fn env(comptime name: [:0]const u8, out: []u8) ?[]const u8 {
    var wkey: [128]u16 = undefined;
    const kn = std.unicode.utf8ToUtf16Le(&wkey, name) catch return null;
    wkey[kn] = 0;
    return readEnvW(@ptrCast(&wkey), out);
}

/// 按 `ZFLY_LIBMPV_DLL` → `libmpv-2.dll`（交给 LoadLibrary 的搜索路径：
/// exe 所在目录 → 系统目录 → PATH）的顺序找。都没有就返回 null。
pub fn open() ?Lib {
    var pbuf: [1024]u8 = undefined;
    const explicit: ?[]const u8 = env(env_dll, &pbuf);

    const mod = blk: {
        if (explicit) |p| {
            if (loadFrom(p)) |m| break :blk m;
            std.debug.print("[libmpv] {s} 指向的 dll 加载失败，退回默认搜索\n", .{p});
        }
        break :blk loadFrom(default_dll);
    } orelse return null;

    return bind(mod) orelse {
        _ = FreeLibrary(mod);
        return null;
    };
}

fn bind(mod: *anyopaque) ?Lib {
    return .{
        .mod = mod,
        .create = sym(mod, "mpv_create", *const fn () callconv(.c) ?*mpv_handle) catch return null,
        .initialize = sym(mod, "mpv_initialize", *const fn (*mpv_handle) callconv(.c) c_int) catch return null,
        .terminate_destroy = sym(mod, "mpv_terminate_destroy", *const fn (*mpv_handle) callconv(.c) void) catch return null,
        .set_option_string = sym(mod, "mpv_set_option_string", *const fn (*mpv_handle, [*:0]const u8, [*:0]const u8) callconv(.c) c_int) catch return null,
        .command_string = sym(mod, "mpv_command_string", *const fn (*mpv_handle, [*:0]const u8) callconv(.c) c_int) catch return null,
        .set_property_string = sym(mod, "mpv_set_property_string", *const fn (*mpv_handle, [*:0]const u8, [*:0]const u8) callconv(.c) c_int) catch return null,
        .get_property_string = sym(mod, "mpv_get_property_string", *const fn (*mpv_handle, [*:0]const u8) callconv(.c) ?[*:0]u8) catch return null,
        .get_property = sym(mod, "mpv_get_property", *const fn (*mpv_handle, [*:0]const u8, c_int, ?*anyopaque) callconv(.c) c_int) catch return null,
        .observe_property = sym(mod, "mpv_observe_property", *const fn (*mpv_handle, u64, [*:0]const u8, c_int) callconv(.c) c_int) catch return null,
        .wait_event = sym(mod, "mpv_wait_event", *const fn (*mpv_handle, f64) callconv(.c) *MpvEvent) catch return null,
        .err_string = sym(mod, "mpv_error_string", *const fn (c_int) callconv(.c) [*:0]const u8) catch return null,
        .free = sym(mod, "mpv_free", *const fn (?*anyopaque) callconv(.c) void) catch return null,
        .render_create = sym(mod, "mpv_render_context_create", *const fn (*?*render_ctx, *mpv_handle, [*]RenderParam) callconv(.c) c_int) catch return null,
        .render_set_update_callback = sym(mod, "mpv_render_context_set_update_callback", *const fn (*render_ctx, ?*const fn (?*anyopaque) callconv(.c) void, ?*anyopaque) callconv(.c) void) catch return null,
        .render_render = sym(mod, "mpv_render_context_render", *const fn (*render_ctx, [*]RenderParam) callconv(.c) c_int) catch return null,
        .render_report_swap = sym(mod, "mpv_render_context_report_swap", *const fn (*render_ctx) callconv(.c) void) catch return null,
        .render_free = sym(mod, "mpv_render_context_free", *const fn (*render_ctx) callconv(.c) void) catch return null,
    };
}
