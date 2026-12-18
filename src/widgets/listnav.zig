//! 列表键盘/选中语义（ListNav）：**只搬行为，不搬引擎**。
//!
//! MyGo 的 `list.go` 有 76KB，其中绝大部分是虚拟化、布局缓存、测量复用；
//! 真正"用起来像样"的部分是这几十行键盘规则，把它单独抽出来，谁都能用，
//! 而且不起窗就能测。规格照 MyGo `input.go` 的列表导航：
//!
//! - ↑/↓ 移一行，**不环绕**（到头就停在头）；
//! - Home / End 到首 / 末；
//! - PageUp / PageDown 走一屏（`page` 行），同样夹在两端；
//! - 选中变化时调用方负责"把选中行滚进可见区"（这里只算下标）。
//!
//! 用法：
//! ```zig
//! if (listnav.fromKey(key)) |m| {
//!     const next = listnav.next(cur, count, m, visible_rows);
//!     if (next != cur) { cur = next; requestFrame(); }
//! }
//! ```

const std = @import("std");

pub const Move = enum { up, down, home, end, page_up, page_down };

/// 把按键映射成导航动作（不认识的键返回 null）。
/// 只认"纯方向"：带修饰键的留给调用方自己截（Ctrl+Home 之类）。
pub fn fromKey(key: u32) ?Move {
    return switch (key) {
        0x26 => .up, // VK_UP
        0x28 => .down, // VK_DOWN
        0x24 => .home, // VK_HOME
        0x23 => .end, // VK_END
        0x21 => .page_up, // VK_PRIOR
        0x22 => .page_down, // VK_NEXT
        else => null,
    };
}

/// 从 `cur` 按 `m` 走到新下标。`count == 0` 时返回 0（空列表没有选中）。
pub fn next(cur: usize, count: usize, m: Move, page: usize) usize {
    if (count == 0) return 0;
    const last = count - 1;
    const c = @min(cur, last);
    return switch (m) {
        .up => if (c == 0) 0 else c - 1,
        .down => @min(c + 1, last),
        .home => 0,
        .end => last,
        .page_up => if (c <= page) 0 else c - page,
        .page_down => @min(c + page, last),
    };
}

/// 把选中行滚进可见区：返回新的 scroll（内容上移为正）。
/// `row_h` 一行高、`view_h` 视口高、`scroll` 当前偏移、`cur` 选中下标。
pub fn reveal(scroll: f32, row_h: f32, view_h: f32, cur: usize) f32 {
    if (row_h <= 0) return scroll;
    const top = @as(f32, @floatFromInt(cur)) * row_h;
    const bottom = top + row_h;
    if (top < scroll) return top;
    if (bottom > scroll + view_h) return bottom - view_h;
    return scroll;
}

/// 选中要跟着**条目**走，而不是跟着行号走：排序或筛选之后，用条目的稳定
/// 标识（这里是数据下标）在新顺序里找回它现在的行号。找不到返回 null
/// （= 被筛掉了，或者数据换了）。
pub fn indexOf(order: []const u16, v: u16) ?usize {
    for (order, 0..) |x, i| {
        if (x == v) return i;
    }
    return null;
}

test "listnav.next：上下不环绕，两端夹住" {
    try std.testing.expectEqual(@as(usize, 0), next(0, 10, .up, 5));
    try std.testing.expectEqual(@as(usize, 1), next(0, 10, .down, 5));
    try std.testing.expectEqual(@as(usize, 9), next(9, 10, .down, 5));
    try std.testing.expectEqual(@as(usize, 9), next(9, 10, .end, 5));
    try std.testing.expectEqual(@as(usize, 0), next(7, 10, .home, 5));
}

test "listnav.next：翻页走一屏且夹住" {
    try std.testing.expectEqual(@as(usize, 7), next(2, 10, .page_down, 5));
    try std.testing.expectEqual(@as(usize, 9), next(7, 10, .page_down, 5));
    try std.testing.expectEqual(@as(usize, 0), next(3, 10, .page_up, 5));
    try std.testing.expectEqual(@as(usize, 2), next(5, 10, .page_up, 3));
}

test "listnav.next：空列表与越界下标都安全" {
    try std.testing.expectEqual(@as(usize, 0), next(3, 0, .down, 5));
    // cur 越界时先夹到 last 再走
    try std.testing.expectEqual(@as(usize, 9), next(99, 10, .down, 5));
}

test "listnav.reveal：只在该滚的时候滚" {
    // 已经可见：不动
    try std.testing.expectEqual(@as(f32, 0), reveal(0, 20, 100, 2));
    // 选中在视口下方：滚到它贴底（第 7 行底 = 160，视口 100 → 滚 60）
    try std.testing.expectEqual(@as(f32, 60), reveal(0, 20, 100, 7));
    // 选中在视口上方：滚到它贴顶
    try std.testing.expectEqual(@as(f32, 20), reveal(80, 20, 100, 1));
    // row_h 为 0 时不动（不该发生，但别崩）
    try std.testing.expectEqual(@as(f32, 5), reveal(5, 0, 100, 3));
}

test "listnav.fromKey：只认方向键" {
    try std.testing.expectEqual(Move.up, fromKey(0x26).?);
    try std.testing.expectEqual(Move.page_down, fromKey(0x22).?);
    try std.testing.expectEqual(@as(?Move, null), fromKey('A'));
}

test "listnav.indexOf：排序/筛选后把选中项追回来" {
    const order = [_]u16{ 7, 3, 9, 1 };
    try std.testing.expectEqual(@as(?usize, 0), indexOf(&order, 7));
    try std.testing.expectEqual(@as(?usize, 3), indexOf(&order, 1));
    // 被筛掉：查不到
    try std.testing.expectEqual(@as(?usize, null), indexOf(&order, 5));
    // 空顺序也安全
    try std.testing.expectEqual(@as(?usize, null), indexOf(&[_]u16{}, 0));
}
