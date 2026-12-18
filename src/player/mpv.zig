//! 外部播放器：mpv 独立进程（不嵌入、无 IPC、Stop 即 kill）
//!
//! 一次性命令行把两条流（画面 + 可选独立音轨）交给 mpv，播完自己关。
//! 唯一加固的地方是 Job：父进程（zfly）无论怎么死，mpv 都跟着死，不留孤儿。

const std = @import("std");
const proc = @import("../win32/proc.zig");

extern "kernel32" fn GetEnvironmentVariableW(name: [*:0]const u16, buf: [*]u16, n: u32) callconv(.winapi) u32;

/// 取值顺序：`ZFLY_MPV` 环境变量 → `mpv.exe`（交给 PATH 找）。
/// 框架不猜用户的安装目录；要指定确切位置，由调用方设环境变量。
pub const default_mpv = "mpv.exe";
/// mpv 自己的日志落到**当前工作目录**（谁在用谁负责，别写死到框架仓库里）
const default_log = "mpv.log";

fn readEnv(key: []const u8, out: []u8) ?[]const u8 {
    var wkey: [128]u16 = undefined;
    const kn = std.unicode.utf8ToUtf16Le(&wkey, key) catch return null;
    wkey[kn] = 0;
    var wbuf: [512]u16 = undefined;
    const n = GetEnvironmentVariableW(@ptrCast(&wkey), &wbuf, wbuf.len);
    if (n == 0 or n >= wbuf.len) return null;
    const bn = std.unicode.utf16LeToUtf8(out, wbuf[0..n]) catch return null;
    return out[0..bn];
}

pub fn mpvPath(out: []u8) []const u8 {
    if (readEnv("ZFLY_MPV", out)) |p| return p;
    // 太长的路径直接退回默认
    if (out.len <= default_mpv.len) return default_mpv;
    @memcpy(out[0..default_mpv.len], default_mpv);
    return out[0..default_mpv.len];
}

fn logPath(out: []u8) []const u8 {
    if (readEnv("ZFLY_MPV_LOG", out)) |p| return p;
    if (out.len <= default_log.len) return default_log;
    @memcpy(out[0..default_log.len], default_log);
    return out[0..default_log.len];
}

pub const Focus = enum { auto, open, never };

pub const Player = struct {
    job: ?proc.Job = null,
    child: ?proc.Child = null,
    /// 调用方指定的 mpv 可执行文件路径。空串 = 走 `ZFLY_MPV` 环境变量 → `mpv.exe`。
    /// 存在的意义：产品把路径存在自己的配置里（用户可见、可改），不必绕一圈设环境变量。
    exe: []const u8 = "",
    /// `--referrer=` 的值。空串 = 不传这条参数。
    /// 框架不猜来源：哪家的直链有防盗链就由调用方自己写（见产品仓的选流代码）。
    referer: []const u8 = "",
    /// `--user-agent=` 的值。空串 = 不传（mpv 用自己的 UA）。
    user_agent: []const u8 = "",
    /// 调用方追加的 mpv 参数，一项一个参数（如 `--script=D:\x\p.lua`）。
    /// 拼在框架固定那批参数之后、URL 之前。空列表 = 不加。
    /// 存在意义：产品要拿播放进度只能靠 mpv 侧脚本往文件里写，
    /// 而挂脚本的开关就是这一条 `--script=`。
    extra_args: []const []const u8 = &.{},
    /// 播放窗口抢不抢焦点。`.auto` = 这条参数压根不传，交给 mpv 自己的默认行为
    /// （0.42 实测默认 `open`，即打开文件时跳到前台）；`.never` = 后台起播；
    /// `.open` = 显式要求跳到前台（mpv 以后改了默认值时用它钉住）。
    /// 框架不替产品定体验：要不要跳到前面是产品决策，写死一条 `never` 会让
    /// 所有"点了播放却没反应"的观感问题都落到框架头上。
    focus: Focus = .auto,

    /// 现在有没有在播（mpv 进程还活着）
    pub fn isPlaying(self: Player) bool {
        if (self.child) |c| return c.alive();
        return false;
    }

    pub fn pid(self: Player) ?u32 {
        if (self.child) |c| return c.pid;
        return null;
    }

    /// 停播：先 Terminate 再放句柄。没有在播时是空操作。
    pub fn stop(self: *Player) void {
        if (self.child) |c| {
            c.kill();
            c.deinit();
            self.child = null;
            std.debug.print("[player] 已停（pid={d}）\n", .{c.pid});
        }
    }

    pub fn deinit(self: *Player) void {
        self.stop();
        if (self.job) |j| j.deinit();
        self.job = null;
    }

    /// 拉起 mpv 播一条。video_url 必填，audio_url 可空（音轨与画面分离的场景才需要）。
    /// 内部先 stop 旧的，避免两个 mpv 抢同一块声卡。
    pub fn play(self: *Player, alloc: std.mem.Allocator, video_url: []const u8, audio_url: ?[]const u8, title: []const u8) !void {
        self.stop();

        if (self.job == null) self.job = try proc.Job.create();

        var mpv_buf: [260]u8 = undefined;
        var log_buf: [260]u8 = undefined;
        // 调用方给了路径就用它（产品配置优先），否则才回落到环境变量/默认
        const mpv = if (self.exe.len > 0) self.exe else mpvPath(&mpv_buf);
        const log = logPath(&log_buf);

        const argv = try self.buildArgv(alloc, mpv, log, video_url, audio_url, title);
        const c = try proc.spawn(alloc, argv.items, .{ .job = self.job.? });
        self.child = c;
        std.debug.print("[player] mpv pid={d} attached={any} title={s}\n", .{ c.pid, c.attached, title });
    }

    /// 组装 mpv 命令行。抽成独立函数是为了能测："抢不抢焦点"这类开关
    /// 一旦写死在参数表里，产品就只能靠 `extra_args` 追加同名单条去覆盖（后者生效），
    /// 每个接入方都得抄一遍。这里让它只在产品明确要求时才出现。
    pub fn buildArgv(
        self: Player,
        alloc: std.mem.Allocator,
        mpv: []const u8,
        log: []const u8,
        video_url: []const u8,
        audio_url: ?[]const u8,
        title: []const u8,
    ) !std.ArrayList([]const u8) {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(alloc, &[_][]const u8{
            mpv,
            "--force-window=yes",
            "--keep-open=no",
            "--hwdec=auto-safe",
            "--no-terminal",
            "--msg-level=all=error",
            "--network-timeout=30",
            // 缓存照旧：直链抖动大，留着更稳
            "--cache=yes",
            "--cache-secs=15",
            "--demuxer-max-bytes=64M",
            "--demuxer-max-back-bytes=32M",
            "--stream-lavf-o=reconnect=1,reconnect_streamed=1,reconnect_delay_max=5",
        });
        // 抢焦点这条只在调用方明确要求时才传，见 `focus` 字段的注释
        if (self.focus == .open) try argv.append(alloc, "--focus-on=open");
        if (self.focus == .never) try argv.append(alloc, "--focus-on=never");
        // 防盗链头只在调用方给了才拼（空串代表"不需要"）
        if (self.referer.len > 0) try argv.append(alloc, try std.fmt.allocPrint(alloc, "--referrer={s}", .{self.referer}));
        if (self.user_agent.len > 0) try argv.append(alloc, try std.fmt.allocPrint(alloc, "--user-agent={s}", .{self.user_agent}));
        // 这三条含运行时值，不能走 comptime 拼接
        try argv.append(alloc, try std.fmt.allocPrint(alloc, "--log-file={s}", .{log}));
        // 标题要单独拼（含中文）
        try argv.append(alloc, try std.fmt.allocPrint(alloc, "--title={s}", .{title}));
        if (audio_url) |a| {
            try argv.append(alloc, try std.fmt.allocPrint(alloc, "--audio-file={s}", .{a}));
        }
        // 调用方追加的参数（脚本、额外缓存策略…）放在 URL 之前
        for (self.extra_args) |p| try argv.append(alloc, p);
        try argv.append(alloc, video_url);
        return argv;
    }
};

test "抢焦点：默认一条都不传，产品要了才拼上" {
    // 命令行的每一项都用 allocPrint 拼出来，统一放 arena 里，测完一把放掉
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base: Player = .{};

    const auto = try base.buildArgv(a, "mpv.exe", "l.log", "http://x/v.mp4", null, "标题");
    try std.testing.expect(!hasArg(auto.items, "--focus-on=never"));
    try std.testing.expect(!hasArg(auto.items, "--focus-on=open"));
    // 不传就等于 mpv 自己的默认（0.42 是 open）；框架不再替产品做这个决定
    try std.testing.expectEqualStrings("http://x/v.mp4", auto.items[auto.items.len - 1]);

    var never = base;
    never.focus = .never;
    const nv = try never.buildArgv(a, "mpv.exe", "l.log", "http://x/v.mp4", null, "标题");
    try std.testing.expect(hasArg(nv.items, "--focus-on=never"));

    var open = base;
    open.focus = .open;
    const op = try open.buildArgv(a, "mpv.exe", "l.log", "http://x/v.mp4", null, "标题");
    try std.testing.expect(hasArg(op.items, "--focus-on=open"));
}

fn hasArg(items: []const []const u8, want: []const u8) bool {
    for (items) |it| if (std.mem.eql(u8, it, want)) return true;
    return false;
}
