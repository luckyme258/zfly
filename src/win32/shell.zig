//! 交给系统去「打开」：URL、目录、文件都走默认关联程序。
//!
//! 为什么框架要有这个：自绘 UI 里所有「点链接」「在资源管理器里显示」
//! 「用默认播放器打开」最终都落到 `ShellExecuteW`。自己拼 `CreateProcess`
//! 会绕开文件关联、URL 协议处理、UAC 提权这些，等于把 shell 重写一遍。
//!
//! 约定：进 UTF-8，宽的转换在这一个文件里做完（和 `dialog.zig` 同一口径）。

const std = @import("std");

/// `SW_SHOWNORMAL`
const SW_SHOWNORMAL: i32 = 1;

extern "shell32" fn ShellExecuteW(
    hwnd: ?*anyopaque,
    op: ?[*:0]const u16,
    file: [*:0]const u16,
    params: ?[*:0]const u16,
    dir: ?[*:0]const u16,
    show: i32,
) callconv(.winapi) ?*anyopaque;

/// 打开任意 shell 目标：`https://…`、`mailto:…`、`D:\path\a.mp4`、`C:\dir`。
///
/// 成功返回 true；目标没有关联程序、被策略拦掉、或路径太长放不下时返回 false，
/// 调用方该做的是提示用户，而不是自己再想办法启动。
pub fn open(target: []const u8) bool {
    if (target.len == 0) return false;
    // 2048 个 u16 足够放下 MAX_PATH 之外的常见长路径；超了就当失败，
    // 不为了极端情况引入一次堆分配（这个调用可能在任何事件回调里发生）。
    var wbuf: [2048]u16 = undefined;
    const n = putUtf16(&wbuf, target) orelse return false;
    wbuf[n] = 0;

    const verb = std.unicode.utf8ToUtf16LeStringLiteral("open");
    const r = ShellExecuteW(null, verb, @ptrCast(&wbuf), null, null, SW_SHOWNORMAL);
    // 返回值是 HINSTANCE：> 32 才算成功，<= 32 是错误码（SE_ERR_*）
    const v = if (r) |p| @intFromPtr(p) else 0;
    return v > 32;
}

/// `open` 的别名，读起来更顺：「打开这个 URL」。
pub fn openUrl(url: []const u8) bool {
    return open(url);
}

/// `open` 的别名：用默认程序打开文件，或打开一个文件夹。
pub fn openPath(path: []const u8) bool {
    return open(path);
}

/// 在资源管理器里打开文件所在目录并选中它（`explorer /select,`）。
pub fn revealInExplorer(path: []const u8) bool {
    if (path.len == 0) return false;
    var wbuf: [2048]u16 = undefined;
    const n = putUtf16(&wbuf, path) orelse return false;
    wbuf[n] = 0;

    const verb = std.unicode.utf8ToUtf16LeStringLiteral("open");
    const exe = std.unicode.utf8ToUtf16LeStringLiteral("explorer.exe");
    // 参数是整串 `/select,<path>`；路径带空格也不用加引号，
    // explorer 认到 `/select,` 之后整段都当路径。
    var pbuf: [2100]u16 = undefined;
    const keep = putUtf16(&pbuf, "/select,") orelse return false;
    const pn = putUtf16(pbuf[keep..], path) orelse return false;
    pbuf[keep + pn] = 0;

    const r = ShellExecuteW(null, verb, exe, @ptrCast(&pbuf), null, SW_SHOWNORMAL);
    const v = if (r) |p| @intFromPtr(p) else 0;
    return v > 32;
}

/// UTF-8 → UTF-16，返回写进去的个数（**不**补 NUL）；放不下返回 null（不静默截断：
/// 路径截断比打开失败更糟，会把用户送到别的文件上）。
fn putUtf16(dst: []u16, s: []const u8) ?usize {
    var n: usize = 0;
    var it = std.unicode.Utf8View.init(s) catch return null;
    var cp = it.iterator();
    while (cp.nextCodepoint()) |c| {
        const need: usize = if (c < 0x10000) 1 else 2;
        if (n + need + 1 > dst.len) return null;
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

test "shell：空目标直接拒绝，不惊动系统" {
    try std.testing.expect(!open(""));
    try std.testing.expect(!openUrl(""));
    try std.testing.expect(!revealInExplorer(""));
}

test "shell.putUtf16：中文 / 代理对 / 截断判定" {
    var buf: [8]u16 = undefined;
    const n = putUtf16(&buf, "链接").?;
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(@as(u16, 0x94FE), buf[0]);

    const m = putUtf16(&buf, "a😀").?;
    try std.testing.expectEqual(@as(usize, 3), m);

    // 8 个 u16：4 个 emoji 就要 8 个，再加结尾 NUL 放不下 → 必须报失败而不是截断
    try std.testing.expect(putUtf16(&buf, "😀😀😀😀") == null);
}
