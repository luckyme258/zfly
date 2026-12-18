//! 文件列表要显示的两样东西：体积和修改时间。
//! 都是纯函数，不起窗就能测（产品页拿真目录当数据源之后，每行都得格式化一次）。
const std = @import("std");

/// 体积：人类可读。`< 1 KB` 按字节，其余保留一位小数；目录传 0 时外层自己写 "<DIR>"。
pub fn fmtSize(buf: []u8, n: u64) []const u8 {
    const k: f64 = 1024;
    if (n < 1024) return std.fmt.bufPrint(buf, "{d} B", .{n}) catch "?";
    if (n < 1024 * 1024) return std.fmt.bufPrint(buf, "{d:.1} KB", .{@as(f64, @floatFromInt(n)) / k}) catch "?";
    if (n < 1024 * 1024 * 1024) return std.fmt.bufPrint(buf, "{d:.1} MB", .{@as(f64, @floatFromInt(n)) / (k * k)}) catch "?";
    return std.fmt.bufPrint(buf, "{d:.2} GB", .{@as(f64, @floatFromInt(n)) / (k * k * k)}) catch "?";
}

/// 修改时间：`YYYY-MM-DD HH:MM`（**UTC**，产品页不做本地时区换算；要显示本地时间
/// 得先查一次 `GetTimeZoneInformation`，那属于产品的事，框架不替它决定）。
pub fn fmtTime(buf: []u8, secs: i64) []const u8 {
    if (secs <= 0) return std.fmt.bufPrint(buf, "-", .{}) catch "?";
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(secs) };
    const ed = es.getEpochDay();
    const yd = ed.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
        yd.year,
        @backingInt(md.month),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
    }) catch "?";
}

test "fmtSize: 字节/KB/MB/GB 四档" {
    var b: [32]u8 = undefined;
    try std.testing.expectEqualStrings("640 B", fmtSize(&b, 640));
    try std.testing.expectEqualStrings("1.0 KB", fmtSize(&b, 1024));
    try std.testing.expectEqualStrings("3.7 MB", fmtSize(&b, 3_874_816));
    try std.testing.expectEqualStrings("1.00 GB", fmtSize(&b, 1024 * 1024 * 1024));
}

test "fmtTime: 纪元与已知时间点" {
    var b: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1970-01-01 00:00", fmtTime(&b, 1));
    // 2026-12-14 09:12 UTC
    try std.testing.expectEqualStrings("2026-12-14 09:12", fmtTime(&b, 1_797_239_520));
    try std.testing.expectEqualStrings("-", fmtTime(&b, 0));
}
