//! 空间导航（Spatial Navigation）：方向键在"停靠点"之间按几何位置走。
//!
//! Tab 走的是**建树顺序**（DOM 顺序），可它和视觉位置不一定一致：侧栏在左、
//! 面板在右，Tab 可能从侧栏最后一行直接跳到面板第一个控件，按上下键却只能在
//! 侧栏里打转。方向键要的是**眼睛看到的方向**，所以这里改用矩形几何挑邻居。
//!
//! 规则（和浏览器 / 电视端的空间导航同一套思路）：
//! 1. 候选必须落在按键方向的半空间里（向右：候选中心在当前中心右边）；
//! 2. 主距离 = 沿按键轴的中心差，次距离 = 垂直于按键轴的间隙（有重叠就是 0）；
//! 3. 代价 = 主距离 + 2 × 次距离 —— 也就是"先看准方向，再看对齐"，
//!    同一条水平线上右边那格永远赢过斜下方那格；
//! 4. 主距离相同再看次距离，然后看谁中心更近；还平就取下标小的（稳定）。
//!
//! 不能用"边到边"的间隙当主距离：宽控件（比如整行输入框）和窄控件（按钮）
//! 混排时，边间隙会偏向又宽又远的那个。中心距离对尺寸不敏感。
//!
//! 纯函数，不起窗就能测。

const std = @import("std");

pub const Dir = enum { up, down, left, right };

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn cx(self: Rect) f32 {
        return self.x + self.w * 0.5;
    }

    pub fn cy(self: Rect) f32 {
        return self.y + self.h * 0.5;
    }
};

pub const Hit = struct {
    /// 候选下标（`cands` 里的位置）
    idx: usize,
    /// 代价，小的赢（诊断用）
    cost: f32,
};

/// 从 `from` 按 `dir` 挑下一个停靠点。没有合适候选返回 null（焦点原地不动）。
pub fn pick(dir: Dir, from: Rect, cands: []const Rect, skip: ?usize) ?Hit {
    var best: ?Hit = null;
    const fcx = from.cx();
    const fcy = from.cy();

    for (cands, 0..) |c, i| {
        if (skip) |k| if (k == i) continue;
        if (c.w <= 0 or c.h <= 0) continue;

        const dx = c.cx() - fcx;
        const dy = c.cy() - fcy;

        // 1. 必须在按键方向的半空间里（留半像素死区，避免正对着时自己跟自己换）
        const main: f32 = switch (dir) {
            .right => if (dx > 0.5) dx else continue,
            .left => if (dx < -0.5) -dx else continue,
            .down => if (dy > 0.5) dy else continue,
            .up => if (dy < -0.5) -dy else continue,
        };

        // 2. 次距离：垂直方向上的间隙（重叠为 0，不是中心差）
        const gap: f32 = switch (dir) {
            .right, .left => blk: {
                const top = @max(from.y, c.y);
                const bot = @min(from.y + from.h, c.y + c.h);
                break :blk @max(0, top - bot);
            },
            .up, .down => blk: {
                const lo = @max(from.x, c.x);
                const hi = @min(from.x + from.w, c.x + c.w);
                break :blk @max(0, lo - hi);
            },
        };

        // 3. 代价
        const cost = main + 2 * gap;
        if (best) |b| {
            if (cost > b.cost + 0.01) continue;
            if (@abs(cost - b.cost) <= 0.01) {
                // 平手：取离得近的（欧氏距离），还平就保留下标小的
                const bn = cands[b.idx];
                const dn = (c.cx() - fcx) * (c.cx() - fcx) + (c.cy() - fcy) * (c.cy() - fcy);
                const db = (bn.cx() - fcx) * (bn.cx() - fcx) + (bn.cy() - fcy) * (bn.cy() - fcy);
                if (dn >= db) continue;
            }
        }
        best = .{ .idx = i, .cost = cost };
    }
    return best;
}

test "spatial：3×3 网格里四向都挑到正确的邻居" {
    var rects: [9]Rect = undefined;
    for (0..3) |r| {
        for (0..3) |c| {
            rects[r * 3 + c] = .{
                .x = @floatFromInt(c * 100),
                .y = @floatFromInt(r * 50),
                .w = 90,
                .h = 30,
            };
        }
    }
    const mid = rects[4]; // (1,1)
    // 下标：0 1 2 / 3 4 5 / 6 7 8
    try std.testing.expectEqual(@as(?usize, 5), pick(.right, mid, &rects, 4).?.idx);
    try std.testing.expectEqual(@as(?usize, 3), pick(.left, mid, &rects, 4).?.idx);
    try std.testing.expectEqual(@as(?usize, 1), pick(.up, mid, &rects, 4).?.idx);
    try std.testing.expectEqual(@as(?usize, 7), pick(.down, mid, &rects, 4).?.idx);
}

test "spatial：同一条水平线上右边那格赢过斜下角" {
    const from = Rect{ .x = 0, .y = 0, .w = 100, .h = 20 };
    const cands = [_]Rect{
        .{ .x = 400, .y = 300, .w = 20, .h = 20 }, // 斜下、远
        .{ .x = 120, .y = 0, .w = 20, .h = 20 }, // 正右、近
    };
    try std.testing.expectEqual(@as(?usize, 1), pick(.right, from, &cands, null).?.idx);
}

test "spatial：右边没东西就原地不动" {
    const from = Rect{ .x = 500, .y = 0, .w = 100, .h = 20 };
    const cands = [_]Rect{.{ .x = 0, .y = 0, .w = 20, .h = 20 }};
    try std.testing.expectEqual(@as(?usize, null), if (pick(.right, from, &cands, null)) |h| h.idx else null);
}

test "spatial：跨列时优先选垂直重叠的那行" {
    // 左列一整条（输入框），右列三行按钮；从输入框按右键应命中中间那行按钮
    const from = Rect{ .x = 0, .y = 0, .w = 300, .h = 120 };
    const cands = [_]Rect{
        .{ .x = 400, .y = 0, .w = 40, .h = 30 },
        .{ .x = 400, .y = 45, .w = 40, .h = 30 },
        .{ .x = 400, .y = 90, .w = 40, .h = 30 },
    };
    // 三行都与输入框垂直重叠 → 次距离都是 0，取中心最近（y=45 那行）
    try std.testing.expectEqual(@as(?usize, 1), pick(.right, from, &cands, null).?.idx);
}

test "spatial：没有候选 / 全在反方向时返回 null" {
    const from = Rect{ .x = 0, .y = 0, .w = 50, .h = 20 };
    try std.testing.expectEqual(@as(?usize, null), if (pick(.left, from, &[_]Rect{}, null)) |h| h.idx else null);
}
