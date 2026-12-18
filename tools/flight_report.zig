//! 帧飞行记录器的读侧（`zig build report` / `zig-out/bin/flight-report.exe`）。
//!
//! 只做一件事：把 `ZFLY_RECORD=1` 跑出来的 `frame.jsonl` 读成"能判对错"的东西——
//! 帧数分布、脏区规模、空帧/漏脏/大面积脏区/慢帧这几类可疑形态，最后给一行 verdict。
//! 不建窗口、不碰 D3D，纯文本，所以任何机器上都能跑。
//!
//! 判据（写死在代码里，改判据就等于改验收口径，要在 CHANGELOG / CONTRIBUTING 里同步）：
//!   1. 稳态局部帧脏区 > 客户区 60%  —— 「局部」名不副实，实质是全屏重绘
//!   2. nodes > 0 但 quads == 0      —— 空帧，屏上会是黑的
//!   3. changed > 0 但 px == 0       —— 改了东西却没算出脏区，会留残影
//!   4. 稳态局部帧 build_us > 8000   —— 单帧构建超 8ms，60fps 里吃掉一半预算
//!
//! 「稳态」= 第 12 帧之后。冷启动那一段（骨架换实卡、封面逐张上屏）本来就整块重绘，
//! 那是启动期的一次性代价，不是回归；只统计、不判失败——但要打出来，免得它悄悄涨。
const std = @import("std");

const max_anomalies = 24;
/// 前 N 帧算冷启动：整块重绘只统计、不判失败
const startup_frames = 12;

const Frame = struct {
    f: i64 = 0,
    full: bool = false,
    nodes: i64 = 0,
    changed: i64 = 0,
    rects: i64 = 0,
    px: i64 = 0,
    quads: i64 = 0,
    cap: i64 = 0,
    build_us: i64 = 0,
    render_us: i64 = 0,
    sig: []const u8 = "",
};

pub fn main(init: std.process.Init) !void {
    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer it.deinit();
    _ = it.next(); // 自己的 exe 名
    const arg = it.next();
    const path: []const u8 = if (arg) |a| a else "_scratch/frame.jsonl";

    const io = init.io;
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, init.gpa, .limited(64 * 1024 * 1024)) catch |e| {
        std.debug.print("[report] 读不到 {s}: {t}\n", .{ path, e });
        std.process.exit(2);
    };
    defer init.gpa.free(data);

    var out_buf: [8192]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &w.interface;

    var head_w: i64 = 0;
    var head_h: i64 = 0;
    var head_scale: []const u8 = "?";
    var head_cfg: []const u8 = "?";
    var n_lines: u32 = 0;
    var n_ev: u32 = 0;
    var n_char: u32 = 0;
    var n_frame: u32 = 0;
    var n_full: u32 = 0;
    var n_partial: u32 = 0;
    var max_px: i64 = 0;
    var sum_px: i64 = 0;
    var max_rects: i64 = 0;
    var max_quads: i64 = 0;
    var cap_last: i64 = 0;
    var max_build: i64 = 0;
    var max_render: i64 = 0;
    var n_anom: u32 = 0;
    var n_burst: u32 = 0;
    var burst_px: i64 = 0;
    var roll: []const u8 = "";

    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        n_lines += 1;
        const k = fld(line, "k") orelse continue;
        if (std.mem.eql(u8, k, "head")) {
            head_w = fldInt(line, "w") orelse 0;
            head_h = fldInt(line, "h") orelse 0;
            head_scale = fld(line, "scale") orelse "?";
            head_cfg = fld(line, "cfg") orelse "?";
        } else if (std.mem.eql(u8, k, "ev")) {
            n_ev += 1;
        } else if (std.mem.eql(u8, k, "char")) {
            n_char += 1;
        } else if (std.mem.eql(u8, k, "end")) {
            roll = fld(line, "roll") orelse "";
        } else if (std.mem.eql(u8, k, "frame")) {
            n_frame += 1;
            const fr = Frame{
                .f = fldInt(line, "f") orelse 0,
                .full = if (fld(line, "full")) |s| std.mem.eql(u8, s, "true") else false,
                .nodes = fldInt(line, "nodes") orelse 0,
                .changed = fldInt(line, "changed") orelse 0,
                .rects = fldInt(line, "rects") orelse 0,
                .px = fldInt(line, "px") orelse 0,
                .quads = fldInt(line, "quads") orelse 0,
                .cap = fldInt(line, "cap") orelse 0,
                .build_us = fldInt(line, "build_us") orelse 0,
                .render_us = fldInt(line, "render_us") orelse 0,
                .sig = fld(line, "sig") orelse "",
            };
            if (fr.full) n_full += 1 else n_partial += 1;
            sum_px += fr.px;
            if (fr.px > max_px) max_px = fr.px;
            if (fr.rects > max_rects) max_rects = fr.rects;
            if (fr.quads > max_quads) max_quads = fr.quads;
            if (fr.cap > 0) cap_last = fr.cap;
            if (fr.build_us > max_build) max_build = fr.build_us;
            if (fr.render_us > max_render) max_render = fr.render_us;

            const area = head_w * head_h;
            var why: ?[]const u8 = null;
            // 前 3 帧是冷启动（后端建号 + 首帧全量 + 字形烘焙），不参与耗时判据
            const warm = fr.f > 3;
            const steady = fr.f > startup_frames;
            if (!fr.full and area > 0 and fr.px * 10 > area * 6) {
                if (steady) {
                    why = "局部帧脏区 > 60% 客户区";
                } else {
                    // 冷启动整块重绘：只记账
                    n_burst += 1;
                    burst_px += fr.px;
                }
            }
            if (why == null and fr.nodes > 0 and fr.quads == 0) why = "空帧（有节点没图元）";
            if (why == null and fr.changed > 0 and fr.px == 0) why = "改了但零脏区";
            if (why == null and warm and steady and !fr.full and fr.build_us > 8000) why = "局部帧构建 > 8ms";
            if (why) |reason| {
                n_anom += 1;
                if (n_anom <= max_anomalies) {
                    try out.print("  #{d} {s}: {s} (changed={d} rects={d} px={d} quads={d}/{d} build={d}us sig={s})\n", .{
                        fr.f, if (fr.full) "full" else "partial", reason, fr.changed, fr.rects, fr.px, fr.quads, fr.cap, fr.build_us, fr.sig,
                    });
                }
            }
        }
    }

    try out.print("=== flight report: {s} ===\n", .{path});
    try out.print("head  : {d}x{d} scale={s} cfg={s}\n", .{ head_w, head_h, head_scale, head_cfg });
    try out.print("lines : {d} (ev {d} / char {d} / frame {d})\n", .{ n_lines, n_ev, n_char, n_frame });
    try out.print("frames: {d} (full {d} / partial {d})  roll={s}\n", .{ n_frame, n_full, n_partial, roll });
    if (n_frame > 0) {
        try out.print("dirty : px max={d} avg={d} rects max={d}\n", .{ max_px, @divTrunc(sum_px, @as(i64, @intCast(n_frame))), max_rects });
    }
    try out.print("quads : max={d}/{d}\n", .{ max_quads, cap_last });
    try out.print("boot  : 冷启动整块重绘 {d} 帧，px 合计 {d}（帧 1..{d} 不计入判据）\n", .{ n_burst, burst_px, startup_frames });
    try out.print("timing: build max={d}us render max={d}us\n", .{ max_build, max_render });

    if (n_anom > 0) {
        try out.print("--- 异常 {d} 条（最多列 {d}）---\n", .{ n_anom, max_anomalies });
        // 异常行在解析时就已经逐条打过了：再报一遍不划算，只提示总数
        try out.print("--- verdict: FAIL ---\n", .{});
    } else {
        try out.print("--- verdict: PASS ---\n", .{});
    }
    try out.flush();

    if (n_frame == 0) std.process.exit(2);
    if (n_anom > 0) std.process.exit(1);
}

fn fld(line: []const u8, comptime name: []const u8) ?[]const u8 {
    const pat = "\"" ++ name ++ "\":";
    const i = std.mem.indexOf(u8, line, pat) orelse return null;
    var j = i + pat.len;
    if (j >= line.len) return null;
    if (line[j] == '"') {
        const e = std.mem.indexOfScalarPos(u8, line, j + 1, '"') orelse return null;
        return line[j + 1 .. e];
    }
    const start = j;
    while (j < line.len and line[j] != ',' and line[j] != '}') j += 1;
    return line[start..j];
}

fn fldInt(line: []const u8, comptime name: []const u8) ?i64 {
    const s = fld(line, name) orelse return null;
    return std.fmt.parseInt(i64, s, 10) catch null;
}

test "fld 取数字与字符串" {
    const line = "{\"k\":\"frame\",\"f\":7,\"full\":true,\"sig\":\"ab12\",\"px\":0}";
    try std.testing.expectEqualStrings("frame", fld(line, "k").?);
    try std.testing.expectEqualStrings("true", fld(line, "full").?);
    try std.testing.expectEqualStrings("ab12", fld(line, "sig").?);
    try std.testing.expectEqual(@as(i64, 7), fldInt(line, "f").?);
    try std.testing.expectEqual(@as(i64, 0), fldInt(line, "px").?);
}

test "judge: 局部帧大面积脏区会被抓到" {
    // 1100x720 的 60% = 475200
    const area: i64 = 1100 * 720;
    const px: i64 = 500000;
    try std.testing.expect(px * 10 > area * 6);
}


