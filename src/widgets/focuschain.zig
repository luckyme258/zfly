//! 焦点链（FocusChain）：Tab / Shift+Tab 在"停靠点"之间走。
//!
//! MyGo 的焦点顺序就是 DOM 顺序（`element.go` 里 `focusables` 按建树顺序收集），
//! Tab 走到下一个、Shift+Tab 走回上一个，**默认环绕**（走到尾巴回开头），
//! 焦点真的变了才把 `focusVisible` 置真——鼠标点击则把它置假，于是"焦点环只在键盘用时出现"。
//! zfly 这边把"收集顺序"交给 `Scene.collectTabStops`（建树顺序，浮层排在后面），
//! 这里只做纯下标运算，不起窗就能测。
//!
//! 规矩：
//! - 当前焦点不在链上（比如点了空白处）时：向下回到第一个，向上到最后一个；
//! - `wrap = false` 时两头夹住，不环绕（给方向键用）；
//! - 空链返回 null，调用方什么都不做。
//!
//! 用法：
//! ```zig
//! const chain = focuschain.Chain{ .stops = stops };
//! if (chain.step(app.focus, dir, true)) |id| app.focus = id;
//! ```

const std = @import("std");

pub const Chain = struct {
    /// 停靠点 id，顺序 = Tab 顺序
    stops: []const u32,

    pub fn len(self: Chain) usize {
        return self.stops.len;
    }

    /// 当前 id 在链上的下标（不在链上返回 null）
    pub fn indexOf(self: Chain, id: u32) ?usize {
        for (self.stops, 0..) |s, i| {
            if (s == id) return i;
        }
        return null;
    }

    /// 从 `cur` 朝 `dir`（+1 下一个 / -1 上一个）走一步。
    pub fn step(self: Chain, cur: ?u32, dir: i32, wrap: bool) ?u32 {
        const n = self.stops.len;
        if (n == 0) return null;
        if (dir == 0) return null;

        const idx: ?usize = if (cur) |c| self.indexOf(c) else null;
        var i: i64 = if (idx) |k| @intCast(@as(i64, @intCast(k))) else if (dir > 0) -1 else @as(i64, @intCast(n));
        i += if (dir > 0) 1 else -1;

        if (wrap) {
            const ni = @mod(i, @as(i64, @intCast(n)));
            return self.stops[@intCast(ni)];
        }
        if (i < 0) i = 0;
        if (i >= @as(i64, @intCast(n))) i = @as(i64, @intCast(n)) - 1;
        return self.stops[@intCast(i)];
    }

    pub fn first(self: Chain) ?u32 {
        return if (self.stops.len == 0) null else self.stops[0];
    }

    pub fn last(self: Chain) ?u32 {
        return if (self.stops.len == 0) null else self.stops[self.stops.len - 1];
    }
};

test "focuschain：Tab 顺序前进、到尾巴环绕" {
    const stops = [_]u32{ 10, 20, 30 };
    const c = Chain{ .stops = &stops };
    try std.testing.expectEqual(@as(?u32, 20), c.step(10, 1, true));
    try std.testing.expectEqual(@as(?u32, 30), c.step(20, 1, true));
    try std.testing.expectEqual(@as(?u32, 10), c.step(30, 1, true)); // 环绕
}

test "focuschain：Shift+Tab 倒退、到头环绕" {
    const stops = [_]u32{ 10, 20, 30 };
    const c = Chain{ .stops = &stops };
    try std.testing.expectEqual(@as(?u32, 10), c.step(20, -1, true));
    try std.testing.expectEqual(@as(?u32, 30), c.step(10, -1, true)); // 环绕
}

test "focuschain：当前不在链上时，向前回第一个、向后到最后一个" {
    const stops = [_]u32{ 10, 20, 30 };
    const c = Chain{ .stops = &stops };
    try std.testing.expectEqual(@as(?u32, 10), c.step(null, 1, true));
    try std.testing.expectEqual(@as(?u32, 30), c.step(null, -1, true));
    // 焦点落在链外（比如点了空白）也照这个走
    try std.testing.expectEqual(@as(?u32, 10), c.step(9999, 1, true));
    try std.testing.expectEqual(@as(?u32, 30), c.step(9999, -1, true));
}

test "focuschain：不环绕时两头夹住" {
    const stops = [_]u32{ 10, 20, 30 };
    const c = Chain{ .stops = &stops };
    try std.testing.expectEqual(@as(?u32, 30), c.step(30, 1, false));
    try std.testing.expectEqual(@as(?u32, 10), c.step(10, -1, false));
}

test "focuschain：空链、dir=0、indexOf" {
    const empty = Chain{ .stops = &.{} };
    try std.testing.expectEqual(@as(?u32, null), empty.step(1, 1, true));
    try std.testing.expectEqual(@as(?u32, null), empty.first());
    try std.testing.expectEqual(@as(?u32, null), empty.last());

    const stops = [_]u32{ 7, 8 };
    const c = Chain{ .stops = &stops };
    try std.testing.expectEqual(@as(?u32, null), c.step(7, 0, true));
    try std.testing.expectEqual(@as(?usize, 1), c.indexOf(8));
    try std.testing.expectEqual(@as(?usize, null), c.indexOf(9));
}
