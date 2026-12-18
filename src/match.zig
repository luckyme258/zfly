//! 产品页"输入即筛"用的子串匹配：ASCII 忽略大小写，非 ASCII 按字节原样比
//! （中文一个字是多字节，按字节比等价于按字符比；不做 Unicode 折叠）。
const std = @import("std");

pub fn ignoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > hay.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        var k: usize = 0;
        while (k < needle.len) : (k += 1) {
            const a = std.ascii.toLower(hay[i + k]);
            const b = std.ascii.toLower(needle[k]);
            if (a != b) break;
        }
        if (k == needle.len) return true;
    }
    return false;
}

test "ignoreCase: 空串恒真、超长恒假" {
    try std.testing.expect(ignoreCase("abc", ""));
    try std.testing.expect(!ignoreCase("ab", "abc"));
}

test "ignoreCase: ASCII 忽略大小写" {
    try std.testing.expect(ignoreCase("从零写一个 GPU UI 框架", "gpu"));
    try std.testing.expect(ignoreCase("gpu", "GPU"));
    try std.testing.expect(!ignoreCase("从零写一个 CPU UI 框架", "gpu"));
}

test "ignoreCase: 中文按字节包含、位置任意" {
    try std.testing.expect(ignoreCase("一次拖拽背后的 12 条消息", "拖拽"));
    try std.testing.expect(ignoreCase("一次拖拽背后的 12 条消息", "条消息"));
    try std.testing.expect(ignoreCase("论注释的保质期", "保质期"));
    try std.testing.expect(!ignoreCase("论注释的保质期", "保真期"));
}
