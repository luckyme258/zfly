//! zcat → zfly 的环境变量兼容层（0.1.x 专用，0.2.0 删）。
//!
//! 为什么不是一个调用点各写一遍兜底：全仓有 74 个环境变量、近 200 处引用，
//! 散落着版本必漏，漏掉的那一个会静默失效（读不到就当没设，不报错）。
//!
//! 做法是在 main 最开头把进程环境里的 `ZCAT_<X>` 原样复制成 `ZFLY_<X>`
//! （新名已存在就不覆盖，新名优先）。此后代码只认 `ZFLY_`，双读由这一处兜住。
//! 删兼容时删掉 main 里那一行调用即可，代码侧没有任何遗留。
//!
//! 唯一允许出现旧名的地方就是本文件——publish 的禁词扫描把它排除。

const std = @import("std");

const kernel32 = struct {
    extern "kernel32" fn GetEnvironmentStringsW() callconv(.winapi) ?[*]u16;
    extern "kernel32" fn FreeEnvironmentStringsW(blk: [*]u16) callconv(.winapi) i32;
    extern "kernel32" fn GetEnvironmentVariableW(name: [*:0]const u16, buf: [*]u16, size: u32) callconv(.winapi) u32;
    extern "kernel32" fn SetEnvironmentVariableW(name: [*:0]const u16, value: ?[*:0]const u16) callconv(.winapi) i32;
};

/// 兼容期仍要认的旧配置文件名字。放在兼容层的理由同环境变量：publish 的禁词扫描
/// 只排除本文件一个，其余任何地方出现旧名都会被拦。
pub const ini_legacy_name = "zcat.ini";

/// 旧前缀。两个前缀等长（5 个字符），所以复制时直接在原名上覆写前 5 个 code unit。
const old_pfx = "ZCAT_";
const new_pfx = "ZFLY_";

/// 把进程环境里的 `ZCAT_<X>` 复制成 `ZFLY_<X>`（新名已有值则跳过）。
///
/// `GetEnvironmentStringsW` 返回的是环境块的一次性副本，遍历期间改进程环境
/// 不会让这个副本失效，可以边读边写。
pub fn aliasLegacyToNew() void {
    const blk = kernel32.GetEnvironmentStringsW() orelse return;
    defer _ = kernel32.FreeEnvironmentStringsW(blk);

    var p: [*]u16 = blk;
    while (p[0] != 0) {
        const item = std.mem.sliceTo(p, 0);
        p += item.len + 1;

        const eq = std.mem.indexOfScalar(u16, item, '=') orelse continue;
        const name = item[0..eq];
        if (name.len <= old_pfx.len) continue;
        if (!asciiPrefixEqIgnoreCase(name, old_pfx)) continue;

        var nb: [128]u16 = undefined;
        if (name.len + 1 > nb.len) continue;
        @memcpy(nb[0..name.len], name);
        const np = std.unicode.utf8ToUtf16LeStringLiteral(new_pfx);
        @memcpy(nb[0..new_pfx.len], np[0..new_pfx.len]);
        nb[name.len] = 0;

        // 新名已经有值就以新名为准，不能用旧值把它盖掉。
        var probe: [2]u16 = undefined;
        if (kernel32.GetEnvironmentVariableW(@ptrCast(&nb), &probe, probe.len) > 0) continue;

        const value = item[eq + 1 ..];
        var vb: [2048]u16 = undefined;
        if (value.len + 1 > vb.len) continue;
        @memcpy(vb[0..value.len], value);
        vb[value.len] = 0;
        _ = kernel32.SetEnvironmentVariableW(@ptrCast(&nb), @ptrCast(&vb));
    }
}

/// Windows 环境变量名不区分大小写，环境块里却保留原始大小写，所以比较要折叠。
fn asciiPrefixEqIgnoreCase(name: []const u16, comptime pfx: []const u8) bool {
    if (name.len < pfx.len) return false;
    for (pfx, 0..) |c, i| {
        var ch = name[i];
        if (ch >= 'a' and ch <= 'z') ch -= 32;
        if (ch != c) return false;
    }
    return true;
}

test "前缀比较折叠大小写" {
    const a = std.unicode.utf8ToUtf16LeStringLiteral("ZCAT_BENCH");
    try std.testing.expect(asciiPrefixEqIgnoreCase(a[0..], "ZCAT_"));
    const b = std.unicode.utf8ToUtf16LeStringLiteral("zcat_bench");
    try std.testing.expect(asciiPrefixEqIgnoreCase(b[0..], "ZCAT_"));
    const c = std.unicode.utf8ToUtf16LeStringLiteral("ZCAT");
    try std.testing.expect(!asciiPrefixEqIgnoreCase(c[0..], "ZCAT_"));
    const d = std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_BENCH");
    try std.testing.expect(!asciiPrefixEqIgnoreCase(d[0..], "ZCAT_"));
}

test "旧名复制成新名，且不覆盖已有新名" {
    const zcat = std.unicode.utf8ToUtf16LeStringLiteral("ZCAT_ZT_ALIAS_PROBE");
    const zfly = std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_ZT_ALIAS_PROBE");
    const v1 = std.unicode.utf8ToUtf16LeStringLiteral("hello");
    // 先清干净，避免上一次运行的残留让结论失真。
    _ = kernel32.SetEnvironmentVariableW(zcat, null);
    _ = kernel32.SetEnvironmentVariableW(zfly, null);
    _ = kernel32.SetEnvironmentVariableW(zcat, v1);

    aliasLegacyToNew();

    var buf: [64]u16 = undefined;
    const n = kernel32.GetEnvironmentVariableW(zfly, &buf, buf.len);
    try std.testing.expect(n == 5);

    // 新名有值时旧名不许盖它。
    const v2 = std.unicode.utf8ToUtf16LeStringLiteral("world");
    _ = kernel32.SetEnvironmentVariableW(zfly, v2);
    aliasLegacyToNew();
    const n2 = kernel32.GetEnvironmentVariableW(zfly, &buf, buf.len);
    try std.testing.expect(n2 == 5);
    try std.testing.expectEqual(@as(u16, 'w'), buf[0]);

    _ = kernel32.SetEnvironmentVariableW(zcat, null);
    _ = kernel32.SetEnvironmentVariableW(zfly, null);
}
