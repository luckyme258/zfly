//! libmpv 扩展的验收页 / 最小用法示例。
//!
//! 跑法：`zig build mpv-demo`（产物 `zig-out/bin/mpv-demo.exe`），
//! 也可以直接 `mpv-demo.exe D:\some\video.mp4` 指定片源。
//! 需要 `libmpv-2.dll`：放到 exe 旁边，或设 `ZFLY_LIBMPV_DLL=<完整路径>`。
//! 不给片源时退到 `av://lavfi:testsrc=size=640x360:rate=30`（ffmpeg 合成测试图，
//! 有跑动的时间码，一眼能看出"帧到底有没有在动"）。
//!
//! ⚠ testsrc 只验功能、不验性能：libavfilter 现场造帧，mpv 对它不做帧率节流，
//! 解码线程会跑满一个核（这台 A4-5300 上实测 170%+）。要看 CPU 请用真实视频文件
//! （同机 720p 实测 19%）。
//!
//! 这个文件同时是"消费方怎么用"的答案，全文只碰门面 `zfly` 的公开 API：
//!   App.setViewHook(takeover)  建自己的整棵树
//!   App.setPreFrame(...)       每帧开头把 mpv 那一帧画进纹理
//!   libmpvPlayer.Player        播放器本体
//!
//! 关键顺序：`setPreFrame` 的回调在 `backend.render()` 之前跑，mpv 污染的
//! immediate context 状态会被 render 开头的那一轮重设盖掉 —— 所以不需要额外 resync。

const std = @import("std");
const zfly = @import("zfly");

const vid_hit: u32 = 9001;

const Demo = struct {
    pl: *zfly.libmpvPlayer.Player,
    pressed_prev: bool = false,
};

fn onPreFrame(ctx: ?*anyopaque) bool {
    const d: *Demo = @ptrCast(@alignCast(ctx.?));
    return d.pl.renderFrame();
}

fn onBuild(ctx: ?*anyopaque, api: *zfly.ViewApi) void {
    const d: *Demo = @ptrCast(@alignCast(ctx.?));
    const sc = api.scene orelse return;
    const sz = api.size();
    const w: f32 = @floatFromInt(sz[0]);
    const h: f32 = @floatFromInt(sz[1]);
    const pad: f32 = 24;

    // 树根是框架给的 `sc.root`（solveRoot 会把它解到整窗），不要在它上面再包一层
    // —— 自己 `sc.box(null, ...)` 建出来的"根"没人给它定尺寸，整棵树会解成 0 高，
    // 最后 quads=0（这个坑踩过一次）。
    const root = sc.root;
    _ = sc.box(root, .{
        .pos = .absolute,
        .inset = .{ .left = 0, .top = 0 },
        .width = w,
        .height = h,
    }, .{ 0.07, 0.07, 0.08, 1 }, 0) catch return;

    // 按视频原始宽高比装进窗口（letterbox），别拉伸
    var aw: f32 = w - pad * 2;
    var ah: f32 = h - pad * 2 - 44;
    const tw: f32 = @floatFromInt(@max(d.pl.tw, 1));
    const th: f32 = @floatFromInt(@max(d.pl.th, 1));
    const ar = tw / th;
    if (aw / ah > ar) aw = ah * ar else ah = aw / ar;
    const vx = (w - aw) * 0.5;
    const vy = pad;

    if (d.pl.tex_id != 0) {
        const vid = sc.imageTex(root, .{
            .pos = .absolute,
            .inset = .{ .left = vx, .top = vy },
            .width = aw,
            .height = ah,
        }, d.pl.tex_id, .{ 0, 0, 1, 1 }) catch return;
        _ = vid.interactive(vid_hit);
    } else {
        // 还没出第一帧：占位框，避免把 TexId=0 当图集采样
        _ = sc.box(root, .{
            .pos = .absolute,
            .inset = .{ .left = vx, .top = vy },
            .width = aw,
            .height = ah,
        }, .{ 0.12, 0.12, 0.14, 1 }, 8) catch return;
    }

    var buf: [192]u8 = undefined;
    const state: []const u8 = if (d.pl.eof) "已播完" else if (d.pl.paused()) "已暂停" else "播放中";
    const txt = std.fmt.bufPrint(
        &buf,
        "{s}   {d:.1}s / {d:.1}s   {d}x{d}   点画面暂停/继续",
        .{ state, d.pl.timePos(), d.pl.duration(), d.pl.tw, d.pl.th },
    ) catch "…";
    _ = sc.label(root, .{
        .pos = .absolute,
        .inset = .{ .left = vx, .top = vy + ah + 12 },
        .width = aw,
    }, txt, 14, .{ 0.75, 0.76, 0.80, 1 }, 400, false) catch {};

    // 按下沿触发一次，避免按住时每帧来回翻
    const pressed = if (api.pressed()) |id| id == vid_hit else false;
    if (pressed and !d.pressed_prev) d.pl.setPause(!d.pl.paused());
    d.pressed_prev = pressed;
}

pub fn main(init: std.process.Init) !void {
    const alloc = std.heap.page_allocator;

    var lib = zfly.libmpv.open() orelse {
        std.debug.print(
            "[mpv-demo] 没找到 libmpv-2.dll。把 dll 放到 exe 旁边，或设 {s}=<完整路径>。\n",
            .{zfly.libmpv.env_dll},
        );
        return;
    };
    defer lib.unload();

    const a = try zfly.App.create(alloc, init.io);
    defer a.destroy(alloc);

    const back = a.backendPtr() orelse return error.NoBackend;
    const pl = zfly.libmpvPlayer.Player.create(lib, back, alloc, a.hwndPtr()) catch |e| {
        std.debug.print("[mpv-demo] 播放器起不来：{s}\n", .{@errorName(e)});
        return;
    };
    defer pl.destroy();

    var d = Demo{ .pl = pl };

    a.setViewHook(.{ .ctx = &d, .takeover = onBuild });
    a.setPreFrame(.{ .ctx = &d, .f = onPreFrame });

    // 片源优先级：命令行第一个参数 > ZFLY_MPV_URL > lavfi 测试图
    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer it.deinit();
    _ = it.next(); // argv[0] 是 exe 自己
    const arg = it.next();
    var ubuf: [1024]u8 = undefined;
    const url: []const u8 = arg orelse (zfly.libmpv.env("ZFLY_MPV_URL", &ubuf) orelse
        "av://lavfi:testsrc=size=640x360:rate=30");
    try pl.play(url);

    try a.run();
}
