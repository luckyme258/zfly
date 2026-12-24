//! libmpv 播放器：把视频**渲染进一张 D3D11 纹理**，交给框架当普通图片采样。
//!
//! 与 `mpv.zig`（外部进程）的分工：
//!   - `mpv.zig`   —— 零依赖降级路径，独立窗口，没有合成能力，`stop()` 即 kill；
//!   - 本文件      —— 扩展路径，需要用户自备 `libmpv-2.dll`，视频成为框架里的一张纹理，
//!                    能圆角、能叠控件、能暂停/拖进度。
//!
//! 帧驱动（关键）：
//!   libmpv 自己在解码线程上跑，出帧时回调 `onUpdate`（可能在任何线程）。回调里只做两件事：
//!   置一个原子标志、PostMessage 唤醒消息泵。真正的 `mpv_render_context_render()`
//!   永远在渲染线程的每帧开头调（render_d3d11.h 明确：别的线程不能同时用 immediate context）。
//!
//! 为什么 `create` 返回 `*Player`（堆上）而不是按值返回：
//!   mpv 的 update callback 里缓存的是播放器自己的地址。结构体一旦被按值拷走，
//!   回调就指向一块已经失效的栈/旧地址 —— 直接崩。放堆上，地址永远不变。
//!
//! 尺寸：FBO 默认按片源（`dwidth/dheight`）建；UI 用 `setTargetSize` 把「视频矩形在屏幕上
//!   占多少物理像素」告诉播放器之后，改按目标尺寸建，由 mpv 的 `dscale` 缩到屏幕尺寸
//!   （只降不升，放大交给 UI 双线性）。片源尺寸一变也重建纹理，重建走 `releaseTexture`
//!   （延迟 2 帧回收），不会和刚提交的 batch 抢 SRV。
//!
//! 音频输出（**框架不接管**）：这里不设 `ao`，音频走 libmpv 自己的输出（Windows 上就是
//!   mpv 自己开 wasapi）。这是有意的选择——不夺走消费方的设备选择权。
//!   代价要说清：**两路播放同时出声不会自己互斥**，音乐 ↔ MV 这类同进程双播放源的互斥
//!   由产品层负责（常见做法：进 MV 先停歌）。要指定设备就通过 `Options.extra_opts`
//!   传 `.{ "ao", "wasapi" }` 这类项，别在这里加框架默认值。

const std = @import("std");
const bmp = @import("libmpv.zig");
const backend_mod = @import("../d3d11_backend/backend.zig");
const dx = @import("../d3d11_backend/dx.zig");
const win32 = @import("../win32/window.zig");
const player_cfg = @import("mpv.zig");

/// 缓冲策略与外部进程那条路径**共用同一套字段**（`mpv.zig` 的 `Cache`）：
/// 换一条播放路径不该悄悄换一套缓冲行为。null = 不传，交给 mpv 默认。
pub const Cache = player_cfg.Cache;

/// 缩放质量。`--scale` 管放大、`--dscale` 管缩小，两个方向分开设。
///
/// 默认从 mitchell 换成 spline36：1080p 片源铺到 1100 宽的客户区是一次 1.7 倍
/// 降采样，mitchell 在这个倍率下明显偏软（"标称 1080p 却很糊"就是这么来的，见 #24）。
/// spline36 降采样锐一档、ringing 很小，成本全在 GPU 上；老核显（HD 7480D）也吃得下，
/// 再往上 lanczos 就不划算了。
///
/// 必须在 `mpv_initialize` 之前设，所以只能从创建口进，不是运行期属性。
pub const Scale = struct {
    up: ?[:0]const u8 = "spline36",
    down: ?[:0]const u8 = "spline36",
    /// 显式打开：降采样时按目标尺寸做低通，避免摩尔纹。默认开。
    correct_downscaling: bool = true,
};

/// `createOpts` 的选项包。字段都有默认值，`.{}` 就是推荐配置。
pub const Options = struct {
    cache: Cache = .{},
    scale: Scale = .{},
    /// 追加/覆盖 mpv 选项：一项一个 `key`、一个 `value`，在 `mpv_initialize` **之前**
    /// 逐条 `mpv_set_option_string`——和外部进程那条路的 `extra_args` 同语义。
    ///
    /// 只能初始化前设的项必须走这里：`ao`、`alang`、`slang`、`audio=no`、`hwdec=no`。
    /// 顺序上排在框架默认与 `cache`/`scale` 之后，所以同名的会**覆盖**框架默认值。
    extra_opts: []const [2][:0]const u8 = &.{},
};

/// `observe_property` 的 reply_userdata，用来在事件里认出是哪个属性。
const obs_time_pos: u64 = 1;
const obs_duration: u64 = 2;
const obs_pause: u64 = 3;

/// 把切片拷进栈缓冲并补 0，给 mpv 当 C 字符串用（0.17 没有 bufPrintZ 了）。
fn toZ(buf: []u8, s: []const u8) ?[:0]u8 {
    if (s.len + 1 > buf.len) return null;
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

/// 把 `Cache` 里非空的项翻成 mpv 选项。`null` 一律跳过——这就是"框架不替产品
/// 定缓冲多大"的落点：不传 = mpv 自己的默认，跟外部进程那条路径完全一致。
fn applyCacheOptions(lib: bmp.Lib, ctx: *bmp.mpv_handle, cache: Cache) void {
    switch (cache.mode) {
        .auto => {},
        .no => setOptStr(lib, ctx, "cache", "no"),
        .yes => setOptStr(lib, ctx, "cache", "yes"),
    }
    var buf: [32]u8 = undefined;
    if (cache.secs) |v| setOptInt(lib, ctx, &buf, "cache-secs", v, "{d}");
    if (cache.max_mib) |v| setOptInt(lib, ctx, &buf, "demuxer-max-bytes", v, "{d}M");
    if (cache.max_back_mib) |v| setOptInt(lib, ctx, &buf, "demuxer-max-back-bytes", v, "{d}M");
    if (cache.network_timeout_secs) |v| setOptInt(lib, ctx, &buf, "network-timeout", v, "{d}");
    if (cache.reconnect) setOptStr(lib, ctx, "stream-lavf-o", "reconnect=1,reconnect_streamed=1,reconnect_delay_max=5");
}

/// 缩放质量。和缓冲策略一样，必须在 initialize 之前落。
fn applyScaleOptions(lib: bmp.Lib, ctx: *bmp.mpv_handle, sc: Scale) void {
    if (sc.up) |v| setOptStr(lib, ctx, "scale", v);
    if (sc.down) |v| setOptStr(lib, ctx, "dscale", v);
    if (sc.correct_downscaling) setOptStr(lib, ctx, "correct-downscaling", "yes");
}

fn setOptStr(lib: bmp.Lib, ctx: *bmp.mpv_handle, name: [:0]const u8, val: [:0]const u8) void {
    const r = lib.set_option_string(ctx, name.ptr, val.ptr);
    if (r < 0) std.debug.print("[libmpv] 选项 {s}={s} 被拒：{s}\n", .{ name, val, lib.errStr(r) });
}

fn setOptInt(lib: bmp.Lib, ctx: *bmp.mpv_handle, buf: []u8, name: [:0]const u8, v: u32, comptime fmt: []const u8) void {
    // 0.17 没有 bufPrintZ：先格式化到 buf 里，末尾自己补哨兵
    const plain = std.fmt.bufPrint(buf[0 .. buf.len - 1], fmt, .{v}) catch return;
    buf[plain.len] = 0;
    setOptStr(lib, ctx, name, buf[0..plain.len :0]);
}

pub const Player = struct {
    /// #25 表态 A：`lib` / `ctx` 是**正规逃生口**，消费方可以直接拿去调 mpv 原生函数。
    /// 框架不承诺这层的兼容性：绕过 `setProperty` 的调用属于消费方自负风险，
    /// 框架若改内部约定（如渲染上下文换渲染 API），只会按 issue 通知，不保证保留旧形态。
    /// 典型用法：`setProperty` 覆盖不到的原生入口，例如
    /// `vd-lavc-threads=1` —— 双核机软解多线程会拖死整机，必须在 `play` 之后立刻钉死线程数。
    ///
    /// 按值持有（里面只是模块句柄 + 一组函数指针），省掉"谁的 Lib 活得更久"的麻烦。
    lib: bmp.Lib,
    back: *backend_mod.Backend,
    alloc: std.mem.Allocator,

    ctx: *bmp.mpv_handle,
    rctx: *bmp.render_ctx = undefined,

    /// 视频纹理。所有权在 backend 的槽位池（adoptTexture 接管），这里只留指针用于渲染。
    tex: ?*dx.Texture2D = null,
    /// 给 UI 用的 TexId；0 = 还没有可用纹理
    tex_id: backend_mod.TexId = 0,
    /// **纹理（FBO）**尺寸：没设显示目标时 == 片源尺寸，设了就 == 目标框（只降不升）。
    /// 拿它算宽高比会在设了目标之后把画面自己拉变形——算比例只能用 `aspect()`。
    tw: u32 = 0,
    th: u32 = 0,
    /// **片源**尺寸（mpv 的 `dwidth/dheight`，解码出来的视频尺寸）。
    /// 算宽高比只能用这一对：`tw/th` 将来会跟着窗口走，拿它算比例会自己把自己拉变形。
    /// 还没解码出尺寸时是 0，UI 读到 0 自己退回 16:9 兜底，不要拿纹理尺寸冒充。
    /// 消费方自己按这一对算比例就够（`aspect()` 只是同一件事的便利包装），不要去找别的字段（#25）。
    src_w: u32 = 0,
    src_h: u32 = 0,

    /// 目标显示尺寸（视频矩形在客户区里占的物理像素）。0 = 不缩放，FBO 跟片源一样大。
    /// 由 `setTargetSize` 写，`ensureSize` 读；只在 UI 确实把画铺到屏幕上时才该有值。
    target_w: u32 = 0,
    target_h: u32 = 0,

    /// 出帧回调往这个窗口 PostMessage，把阻塞在 WaitMessage 的消息泵叫醒
    hwnd: win32.HWND = null,
    /// 有新帧待渲染（mpv 线程写、渲染线程清）
    new_frame: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// 诊断：mpv 回调次数 / 真正渲染进纹理的次数。排查"画面不动"时看这两个数。
    cb_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    render_count: u32 = 0,
    /// 回调里 PostMessage 失败过几次（没有 hwnd 或窗口已销毁）
    wake_fail: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    eof: bool = false,
    started: bool = false,

    /// 订阅来的属性缓存（mpv 一变就推，pumpEvents 里写，UI 线程读）。
    /// 这几个值以前是每帧 get_property 现查，播放忙的时候一帧要堵几十毫秒。
    pos: f64 = 0,
    dur: f64 = 0,
    is_paused: bool = false,

    /// 建播放器 + render context。失败自己收尾，不留半截状态。
    /// 建播放器：缓冲策略一条都不传，交给 mpv 自己的默认值。
    /// 这条是老的 4 参签名，保留它是为了不让已有调用方（消费仓）跟着改代码。
    pub fn create(
        lib: bmp.Lib,
        back: *backend_mod.Backend,
        alloc: std.mem.Allocator,
        hwnd: win32.HWND,
    ) !*Player {
        return createEx(lib, back, alloc, hwnd, .{});
    }

    /// 建播放器并显式指定缓冲策略。要在 `mpv_initialize` 之前设，所以只能从创建口进。
    pub fn createEx(
        lib: bmp.Lib,
        back: *backend_mod.Backend,
        alloc: std.mem.Allocator,
        hwnd: win32.HWND,
        cache: Cache,
    ) !*Player {
        return createOpts(lib, back, alloc, hwnd, .{ .cache = cache });
    }

    /// 建播放器并指定全部选项（缓冲策略 + 缩放质量）。都在 `mpv_initialize` 之前落。
    pub fn createOpts(
        lib: bmp.Lib,
        back: *backend_mod.Backend,
        alloc: std.mem.Allocator,
        hwnd: win32.HWND,
        opts_in: Options,
    ) !*Player {
        const ctx = lib.create() orelse return error.MpvCreateFailed;
        errdefer lib.terminate_destroy(ctx);

        // 先设选项再 initialize（mpv 的硬性顺序）。
        // vo=libmpv 是 render API 的前提：不设它，render context 建不起来。
        const opts = [_][2][:0]const u8{
            .{ "vo", "libmpv" },
            .{ "hwdec", "auto-safe" }, // 设备不是 SINGLETHREADED，d3d11va 直接可用
            .{ "idle", "yes" },
            .{ "audio-display", "no" }, // 纯音频也不开空窗口
            .{ "keep-open", "no" },
            .{ "terminal", "no" },
            .{ "msg-level", "all=error" },
            .{ "osc", "no" },
            .{ "input-default-bindings", "no" },
            .{ "input-vo-keyboard", "no" },
        };
        for (opts) |kv| {
            const r = lib.set_option_string(ctx, kv[0].ptr, kv[1].ptr);
            if (r < 0) std.debug.print("[libmpv] 选项 {s}={s} 被拒：{s}\n", .{ kv[0], kv[1], lib.errStr(r) });
        }
        // 缓冲策略也必须在 initialize 之前设，否则 mpv 已经按默认值建好 demuxer
        applyCacheOptions(lib, ctx, opts_in.cache);
        applyScaleOptions(lib, ctx, opts_in.scale);
        // 消费方的追加项排最后：同名的覆盖框架默认（例：`hwdec=no`、`ao=wasapi`）
        for (opts_in.extra_opts) |kv| setOptStr(lib, ctx, kv[0], kv[1]);

        const ri = lib.initialize(ctx);
        if (ri < 0) {
            std.debug.print("[libmpv] mpv_initialize 失败：{s}\n", .{lib.errStr(ri)});
            return error.MpvInitFailed;
        }

        // 订阅三个属性，之后 UI 读的是本地缓存，不再每帧跨线程 get_property。
        // reply_userdata 用序号，pumpEvents 里据此分类；0 表示"不关心返回值"。
        _ = lib.observe_property(ctx, obs_time_pos, "time-pos", bmp.FORMAT_DOUBLE);
        _ = lib.observe_property(ctx, obs_duration, "duration", bmp.FORMAT_DOUBLE);
        _ = lib.observe_property(ctx, obs_pause, "pause", bmp.FORMAT_FLAG);

        const self = try alloc.create(Player);
        errdefer alloc.destroy(self);
        self.* = .{
            .lib = lib,
            .back = back,
            .alloc = alloc,
            .ctx = ctx,
            .hwnd = hwnd,
        };

        var init_params = bmp.D3d11InitParams{ .device = @ptrCast(back.rawDevice()) };
        // 渲染后端默认 gpu-next；老显卡（比如 HD7480D + 2015 驱动）上 gpu 明显更省，
        // 用 ZFLY_MPV_RENDERER=gpu 可以切。
        var rbuf: [32]u8 = undefined;
        const rsel = bmp.env("ZFLY_MPV_RENDERER", &rbuf) orelse "gpu-next";
        var rname_buf: [32]u8 = undefined;
        const rname = toZ(&rname_buf, rsel) orelse "gpu-next";
        var params = [_]bmp.RenderParam{
            .{ .type = bmp.PARAM_API_TYPE, .data = @ptrCast(@constCast(bmp.api_type_d3d11.ptr)) },
            .{ .type = bmp.PARAM_D3D11_INIT_PARAMS, .data = @ptrCast(&init_params) },
            .{ .type = bmp.PARAM_RENDERER, .data = @ptrCast(@constCast(rname)) },
            .{ .type = bmp.PARAM_INVALID, .data = null },
        };
        var rctx: ?*bmp.render_ctx = null;
        const rc = lib.render_create(&rctx, ctx, &params);
        if (rc < 0 or rctx == null) {
            std.debug.print("[libmpv] render context 建不起来：{s}（确认 vo=libmpv 与 dll >= 0.39）\n", .{lib.errStr(rc)});
            return error.RenderContextFailed;
        }
        self.rctx = rctx.?;
        // self 在堆上，地址稳定，可以直接把指针交给 mpv
        lib.render_set_update_callback(self.rctx, onUpdate, @ptrCast(self));
        return self;
    }

    /// mpv 线程的"我出帧了"通知。只做原子写 + 唤醒，绝不碰 D3D。
    fn onUpdate(cb_ctx: ?*anyopaque) callconv(.c) void {
        const p: *Player = @ptrCast(@alignCast(cb_ctx orelse return));
        p.new_frame.store(true, .release);
        const n = p.cb_count.fetchAdd(1, .monotonic) + 1;
        if (p.hwnd) |h| {
            if (win32.PostMessageW(h, win32.WM_APP + 1, 0, 0) == 0) _ = p.wake_fail.fetchAdd(1, .monotonic);
        } else {
            _ = p.wake_fail.fetchAdd(1, .monotonic);
        }
        if (n % 120 == 1) std.debug.print("[libmpv] 出帧回调 #{d}（wake_fail={d}）\n", .{ n, p.wake_fail.load(.monotonic) });
    }

    pub fn play(self: *Player, url: []const u8) !void {
        // 0.17 没有 allocPrintZ 了，拿带哨兵的版本（mpv 要的是 C 字符串）
        const z = try std.fmt.allocPrintSentinel(self.alloc, "loadfile {s} replace", .{url}, 0);
        defer self.alloc.free(z);
        const r = self.lib.command_string(self.ctx, z.ptr);
        if (r < 0) {
            std.debug.print("[libmpv] loadfile 失败：{s}\n", .{self.lib.errStr(r)});
            return error.CommandFailed;
        }
        self.eof = false;
        self.started = true;
    }

    pub fn stop(self: *Player) void {
        _ = self.lib.command_string(self.ctx, "stop");
        self.eof = true;
    }

    pub fn setPause(self: *Player, on: bool) void {
        _ = self.lib.set_property_string(self.ctx, "pause", if (on) "yes" else "no");
        // 乐观写缓存：状态栏当帧就该变，不用等 mpv 把事件推回来
        self.is_paused = on;
    }

    /// 运行时写属性（字符串形式），成功返回 true。
    ///
    /// `volume` / `mute` / `speed` / `aid` / `vid` / `sid` / `alang` / `slang` 全走这一条，
    /// 框架不为每个属性铺一个方法（面会越铺越宽，见 #21）。
    /// 只能在初始化前设的项（`ao`、`audio=no`、`alang` 之类）不在这里，走 `Options.extra_opts`。
    pub fn setProperty(self: *Player, name: []const u8, value: []const u8) bool {
        var nb: [96]u8 = undefined;
        var vb: [256]u8 = undefined;
        const nz = toZ(&nb, name) orelse {
            std.debug.print("[libmpv] setProperty：属性名太长（{d} 字节）\n", .{name.len});
            return false;
        };
        const vz = toZ(&vb, value) orelse {
            std.debug.print("[libmpv] setProperty {s}：值太长（{d} 字节）\n", .{ name, value.len });
            return false;
        };
        const r = self.lib.set_property_string(self.ctx, nz.ptr, vz.ptr);
        if (r < 0) {
            std.debug.print("[libmpv] setProperty {s}={s} 被拒：{s}\n", .{ name, value, self.lib.errStr(r) });
            return false;
        }
        return true;
    }

    /// 运行时读属性（字符串形式），值写进调用方给的 `buf`，返回切出来的那片。
    /// 读不到（属性不存在 / 还没有值）或值比 `buf` 长，都返回 null 并说明原因。
    ///
    /// `track-list` 这类 JSON 属性也走这里；解析归调用方——框架不规定它的形状，
    /// 免得把 mpv 的 JSON 版本绑进接口。
    pub fn getProperty(self: *Player, name: []const u8, buf: []u8) ?[]const u8 {
        var nb: [96]u8 = undefined;
        const nz = toZ(&nb, name) orelse return null;
        const raw = self.lib.get_property_string(self.ctx, nz.ptr) orelse return null;
        defer self.lib.free(@ptrCast(raw));
        const s = std.mem.span(raw);
        if (s.len > buf.len) {
            std.debug.print("[libmpv] getProperty {s}：值 {d} 字节超过缓冲 {d}\n", .{ name, s.len, buf.len });
            return null;
        }
        @memcpy(buf[0..s.len], s);
        return buf[0..s.len];
    }

    /// 运行时读数值属性（double）。`volume` / `speed` / `width` / `height` 用这个，
    /// 省掉一次字符串解析；读不到返回 null。
    pub fn getPropertyF64(self: *Player, name: []const u8) ?f64 {
        var nb: [96]u8 = undefined;
        const nz = toZ(&nb, name) orelse return null;
        var v: f64 = 0;
        const r = self.lib.get_property(self.ctx, nz.ptr, bmp.FORMAT_DOUBLE, @ptrCast(&v));
        if (r < 0) return null;
        return v;
    }

    /// UI 每帧告诉播放器「这块视频矩形将来占多少**物理像素**」。
    ///
    /// 参数：`w`/`h` 是 **DIP**（客户区逻辑像素），`dpi` 传 `api.scale`；两者相乘才是物理像素。
    ///
    /// 为什么要走这条路（#24 第二步）：FBO 固定按片源原生尺寸建时，UI 只能拿这张纹理做一次
    /// 缩放上屏；`mip_levels = 1` + 单级双线性等于每 2×2 源像素只采一个点，1080p 也发糊。
    /// 设了目标之后这次缩放改由 mpv 的 `dscale` 做（默认 `spline36` + `correct-downscaling`），
    /// UI 侧拿到的基本就是 1:1，少缩一次、这一次还带低通。
    ///
    /// **传的必须是 UI 真正绘制出来的那块物理像素**（#24 里消费方踩过）：传小了（例如只传内容框、
    /// 或先减了 padding 又减边框）会退化成「mpv 缩一次 → UI 再缩一次」，比不传还糊。
    ///
    /// 三条护栏：
    ///   1. **只降不升**：目标比片源大时仍按片源建，放大交给 UI 双线性——比让这台
    ///      HD 7480D 在 GPU 上再跑一遍 spline36 划算。
    ///   2. **按片源宽高比落在目标框内**：UI 传的矩形比例哪怕有偏差，也不会把黑边烘进纹理。
    ///   3. **量化到 8 的倍数 + 5% 死区**：拖窗口时坐标会抖 1~2px，不设死区就每帧重建纹理
    ///      （releaseTexture + CreateTexture2D + mpv 重配 vo），画面直接闪黑。
    pub fn setTargetSize(self: *Player, w: f32, h: f32, dpi: f32) void {
        if (!(w > 0) or !(h > 0) or !(dpi > 0)) return; // NaN 也走这条
        if (w < 16 or h < 16) return; // 还没布局出来，别建 8×8 的纹理
        const px_w: u32 = @intFromFloat(@max(16.0, w * dpi));
        const px_h: u32 = @intFromFloat(@max(16.0, h * dpi));
        const qw: u32 = (px_w + 4) / 8 * 8;
        const qh: u32 = (px_h + 4) / 8 * 8;
        if (qw == self.target_w and qh == self.target_h) return;
        if (self.target_w > 0 and self.target_h > 0) {
            const dw = if (qw > self.target_w) qw - self.target_w else self.target_w - qw;
            const dh = if (qh > self.target_h) qh - self.target_h else self.target_h - qh;
            if (dw * 20 < self.target_w and dh * 20 < self.target_h) return;
        }
        self.target_w = qw;
        self.target_h = qh;
        self.ensureSize();
    }

    /// 不再按目标尺寸建纹理，退回「FBO 跟片源一样大」（离屏导出、探针用）。
    pub fn clearTargetSize(self: *Player) void {
        if (self.target_w == 0 and self.target_h == 0) return;
        self.target_w = 0;
        self.target_h = 0;
        self.ensureSize();
    }

    /// 片源宽高比（mpv 的 `dwidth/dheight`），UI 画 letterbox、算视频矩形只能用这个。
    /// 还没解码出尺寸时给 16:9；拿到新尺寸后 UI 重排一次就对了。
    pub fn aspect(self: *const Player) f32 {
        if (self.src_w > 0 and self.src_h > 0) {
            return @as(f32, @floatFromInt(self.src_w)) / @as(f32, @floatFromInt(self.src_h));
        }
        return 16.0 / 9.0;
    }

    /// 只读缓存，不查 mpv（查一次要拿 core lock，播放忙时能堵几十毫秒）。
    pub fn paused(self: *const Player) bool {
        return self.is_paused;
    }

    pub fn timePos(self: *const Player) f64 {
        return self.pos;
    }

    pub fn duration(self: *const Player) f64 {
        return self.dur;
    }

    fn getF64(self: *Player, comptime name: [:0]const u8) f64 {
        var v: f64 = 0;
        if (self.lib.get_property(self.ctx, name.ptr, bmp.FORMAT_DOUBLE, &v) < 0) return 0;
        return v;
    }

    /// 绝对跳转（秒）。走属性而不是 `seek` 命令，便于将来接进度条拖拽。
    pub fn seekAbs(self: *Player, sec: f64) void {
        var buf: [64]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d:.3}", .{@max(sec, 0)}) catch return;
        if (s.len + 1 >= buf.len) return;
        buf[s.len] = 0;
        _ = self.lib.set_property_string(self.ctx, "time-pos", buf[0..s.len :0].ptr);
    }

    /// 是否已经拿到可渲染的纹理（UI 据此决定画视频还是占位）
    pub fn hasFrame(self: *const Player) bool {
        return self.tex_id != 0;
    }

    /// 每帧由渲染线程在 `backend.render()` **之前**调。
    /// 返回 true 表示这帧纹理内容变了，调用方需要整屏重绘（diff 看不出纹理内容变化）。
    pub fn renderFrame(self: *Player) bool {
        self.pumpEvents();
        if (!self.new_frame.swap(false, .acquire)) return false;
        if (self.tex == null) {
            self.ensureSize();
            if (self.tex == null) return false;
        }
        var fbo = bmp.D3d11Fbo{ .tex = @ptrCast(self.tex.?) };
        var params = [_]bmp.RenderParam{
            .{ .type = bmp.PARAM_D3D11_FBO, .data = @ptrCast(&fbo) },
            .{ .type = bmp.PARAM_INVALID, .data = null },
        };
        const r = self.lib.render_render(self.rctx, &params);
        if (r < 0) {
            std.debug.print("[libmpv] render 失败：{s}\n", .{self.lib.errStr(r)});
            return false;
        }
        self.lib.render_report_swap(self.rctx);
        self.render_count += 1;
        if (self.render_count % 120 == 1) {
            std.debug.print("[libmpv] 渲染 #{d}  {d}x{d}\n", .{ self.render_count, self.tw, self.th });
        }
        return true;
    }

    /// 非阻塞抽事件：只关心"加载完了"（定尺寸）、"播完了"和三个订阅属性。
    fn pumpEvents(self: *Player) void {
        while (true) {
            const ev = self.lib.wait_event(self.ctx, 0);
            switch (ev.event_id) {
                bmp.EVENT_NONE => return,
                bmp.EVENT_FILE_LOADED => self.ensureSize(),
                bmp.EVENT_END_FILE => self.eof = true,
                bmp.EVENT_PROPERTY_CHANGE => self.onPropChange(ev),
                bmp.EVENT_SHUTDOWN => {
                    self.eof = true;
                    return;
                },
                else => {},
            }
        }
    }

    /// 订阅属性变化。`data` 指向事件内联存储，拷出来就完事，别留指针。
    fn onPropChange(self: *Player, ev: *bmp.MpvEvent) void {
        const p: *bmp.MpvEventProperty = @ptrCast(@alignCast(ev.data orelse return));
        switch (ev.reply_userdata) {
            obs_time_pos => {
                if (p.format != bmp.FORMAT_DOUBLE or p.data == null) return;
                self.pos = @as(*const f64, @ptrCast(@alignCast(p.data.?))).*;
            },
            obs_duration => {
                if (p.format != bmp.FORMAT_DOUBLE or p.data == null) return;
                self.dur = @as(*const f64, @ptrCast(@alignCast(p.data.?))).*;
            },
            obs_pause => {
                if (p.format != bmp.FORMAT_FLAG or p.data == null) return;
                self.is_paused = @as(*const c_int, @ptrCast(@alignCast(p.data.?))).* != 0;
            },
            else => {},
        }
    }

    /// 把目标框按片源宽高比收进框内，并只降不升。片源尺寸未知时原样返回目标框。
    /// 返回的宽高必然是「不超出目标框、不超出片源、保持片源比例」的那个矩形。
    fn fitTarget(self: *const Player) [2]u32 {
        const bw = self.target_w;
        const bh = self.target_h;
        if (self.src_w == 0 or self.src_h == 0) return .{ bw, bh };
        const src_aspect = @as(f64, @floatFromInt(self.src_w)) / @as(f64, @floatFromInt(self.src_h));
        const box_aspect = @as(f64, @floatFromInt(bw)) / @as(f64, @floatFromInt(bh));
        var w: u32 = bw;
        var h: u32 = bh;
        if (box_aspect > src_aspect) {
            // 框比片源宽：按高度定，宽度收窄，左右不留黑边
            w = @intFromFloat(@as(f64, @floatFromInt(bh)) * src_aspect);
        } else {
            h = @intFromFloat(@as(f64, @floatFromInt(bw)) / src_aspect);
        }
        // 只降不升：放大交给 UI 双线性，别让老核显再跑一遍 spline36
        w = @min(w, self.src_w);
        h = @min(h, self.src_h);
        return .{ @max(w, 16), @max(h, 16) };
    }

    /// 按 `dwidth/dheight` 建或换纹理。尺寸没变就什么都不做。
    fn ensureSize(self: *Player) void {
        var w: i64 = 0;
        var h: i64 = 0;
        if (self.lib.get_property(self.ctx, "dwidth", bmp.FORMAT_INT64, &w) < 0) w = 0;
        if (self.lib.get_property(self.ctx, "dheight", bmp.FORMAT_INT64, &h) < 0) h = 0;
        // 片源尺寸和纹理尺寸各算各的（#24）。dwidth 还没出来就保持 0，
        // 不拿 1280×720 的兜底去冒充片源——那会让 UI 以为这是 720p 的片子。
        if (w > 0 and h > 0) {
            const sw: u32 = @intCast(@min(w, 7680));
            const sh: u32 = @intCast(@min(h, 4320));
            if (sw != self.src_w or sh != self.src_h) {
                self.src_w = sw;
                self.src_h = sh;
                std.debug.print("[libmpv] 片源 {d}x{d}（纹理 {d}x{d}）\n", .{ sw, sh, self.tw, self.th });
            }
        }
        // 目标尺寸优先；没有目标（或 UI 还没说要多大）就退回片源原生尺寸
        var tw: u32 = 0;
        var th: u32 = 0;
        if (self.target_w > 0 and self.target_h > 0) {
            const box = self.fitTarget();
            tw = box[0];
            th = box[1];
        } else {
            // 还没解码出尺寸：先给 16:9 兜底，等 FILE_LOADED 再来一次就换对了
            tw = if (w > 0) @intCast(w) else 1280;
            th = if (h > 0) @intCast(h) else 720;
        }
        // 上限挡一下离谱的 8K 源（老卡纹理上限 16384，这里再收一档省显存）
        tw = @min(tw, 3840);
        th = @min(th, 2160);
        if (tw == self.tw and th == self.th and self.tex != null) return;

        if (self.tex_id != 0) {
            self.back.releaseTexture(self.tex_id);
            self.tex_id = 0;
            self.tex = null;
        }
        const t = self.back.createVideoTarget(tw, th) catch |e| {
            std.debug.print("[libmpv] 建 {d}x{d} 视频纹理失败：{s}\n", .{ tw, th, @errorName(e) });
            return;
        };
        // adoptTexture 接管这张纹理的这份引用，后面由 releaseTexture 回收
        const id = self.back.adoptTexture(t) catch |e| {
            std.debug.print("[libmpv] 纹理进池失败：{s}\n", .{@errorName(e)});
            dx.releaseUnknown(@ptrCast(t));
            return;
        };
        self.tex = t;
        self.tex_id = id;
        self.tw = tw;
        self.th = th;
        std.debug.print("[libmpv] 视频纹理 {d}x{d} → TexId={d}（片源 {d}x{d}，目标 {d}x{d}）\n", .{ tw, th, id, self.src_w, self.src_h, self.target_w, self.target_h });
    }

    /// 显卡设备重建之后调用：把我们手上的视频纹理忘掉。
    /// 槽位在 backend 重建时已经全空了，所以这里**不能**再 `releaseTexture`
    /// （那是在新设备的槽位池里找一个不存在的 id），只把指针和 id 作废。
    /// 下一次 `renderFrame` 会走 `ensureSize` 重新建一张、并重新交给 mpv 当 FBO。
    pub fn onDeviceLost(self: *Player) void {
        self.tex = null;
        self.tex_id = 0;
        self.tw = 0;
        self.th = 0;
        std.debug.print("[libmpv] 设备重建：视频纹理作废，等下一帧重建\n", .{});
    }

    /// 释放播放器并回收它占的纹理槽。模块本身由调用方决定要不要 unload。
    pub fn destroy(self: *Player) void {
        self.lib.render_set_update_callback(self.rctx, null, null);
        self.lib.render_free(self.rctx);
        self.lib.terminate_destroy(self.ctx);
        if (self.tex_id != 0) {
            self.back.releaseTexture(self.tex_id);
            self.tex_id = 0;
            self.tex = null;
        }
        const a = self.alloc;
        a.destroy(self);
    }
};
