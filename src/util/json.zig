//! `std.json.Value` 的取值小工具，全工程唯一一份。
//!
//! 存在理由：`wall.zig` 和 `detail.zig` 各自已经写了一份 `strOf / intOf / boolOf`，
//! 再加 `bili/client.zig` 就是第三份。这里收拢成一处，后来者 import 这个。
//!
//! 两套口径并存，是为了两边都不用改调用风格：
//!   - `get / str / int / ...`   返回 optional，找不到就 null（新代码用这套）
//!   - `strOf / intOf / boolOf`  收 `?Value`、返回带默认的非 optional（老代码用的那套）
//!
//! 不做「严格模式」（类型不符直接报错）：B 站同一个字段的类型并不稳定，
//! `duration` 在 playurl 是整数、在搜索结果是 `"mm:ss"`，硬校验只会天天误报。

const std = @import("std");

pub const Value = std.json.Value;

/// 对象里按 key 取，不是对象就 null。
pub fn get(v: Value, key: []const u8) ?Value {
    return switch (v) {
        .object => |o| o.get(key),
        else => null,
    };
}

/// 数组按下标取，越界或不是数组就 null。
pub fn at(v: Value, index: usize) ?Value {
    return switch (v) {
        .array => |a| if (index < a.items.len) a.items[index] else null,
        else => null,
    };
}

pub fn arr(v: Value) ?[]const Value {
    return switch (v) {
        .array => |a| a.items,
        else => null,
    };
}

/// 按路径逐层取：`path(v, &.{ "data", "list" })`。
pub fn path(v: Value, keys: []const []const u8) ?Value {
    var cur = v;
    for (keys) |k| {
        cur = get(cur, k) orelse return null;
    }
    return cur;
}

pub fn str(v: Value) ?[]const u8 {
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

pub fn int(v: Value) ?i64 {
    return switch (v) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => null,
    };
}

pub fn float(v: Value) ?f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

pub fn boolean(v: Value) ?bool {
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}

// ---------- 带默认的便捷口径（对齐 wall.zig / detail.zig 现有写法） ----------

pub fn strOf(v: ?Value) []const u8 {
    return if (v) |x| (str(x) orelse "") else "";
}

pub fn intOf(v: ?Value) i64 {
    return if (v) |x| (int(x) orelse 0) else 0;
}

pub fn boolOf(v: ?Value) bool {
    return if (v) |x| (boolean(x) orelse false) else false;
}

/// 解析一整段 body。失败给 `error.BadJson`（调用方统一处理，不抛 std.json 的十几个错误名）。
pub fn parse(alloc: std.mem.Allocator, body: []const u8) error{BadJson}!Value {
    const parsed = std.json.parseFromSlice(Value, alloc, body, .{}) catch return error.BadJson;
    return parsed.value;
}
