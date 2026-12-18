//! 网格轨道求解（纯函数，不起窗就能测）。
//!
//! 只做三档轨道：**fixed**（固定像素）、**fr**（按权重分剩余）、**auto**（按内容，
//! 没有 fr 时退化成"平分剩余"）。横竖两向共用同一套——`gap` 由调用方换成
//! 横向或纵向的间距，语义不变。
//!
//! 为什么单独拎出来：`layout.zig` 的 `place` 里全是像素累加和"要不要重摆子树"的
//! 判断，插进去就再也测不了了。把"该多宽"算成纯函数，`place` 只负责把结果摆上去，
//! 轨道算法的边界（缺口比内容还宽、fr 权重为 0、auto 自然尺寸为 0）都能在这里钉死。

const std = @import("std");

pub const Track = union(enum) {
    /// 固定像素
    fixed: f32,
    /// 剩余空间按权重分（权重 <= 0 视为不参与）
    fr: f32,
    /// 按内容：`naturals[i]` 给这一档的自然尺寸；没有 fr 档时还会平分剩余空间
    auto,
};

/// 一个单元格的落点（col/row 从 0 起，span 最小 1）
pub const Cell = struct {
    col: usize = 0,
    row: usize = 0,
    col_span: usize = 1,
    row_span: usize = 1,
};

/// 求解一维轨道。`avail` 是可用总长（gap 也算在内），结果写进 `out`（长度 >= tracks.len），
/// 返回实际占用的总长（含 gap）。
///
/// 规则：
/// - 先算 fixed + auto 的自然尺寸，加上 gap，剩下的才是"可分配空间"；
/// - 有 fr 档：剩余全给 fr，按权重摊，auto 档只占自然尺寸；
/// - 没有 fr 档但有 auto 档：剩余按 auto 档个数平分（"至少撑满一行"的直觉）；
/// - 剩余为负（内容撑爆）：不压缩，照自然尺寸摆，`out` 总和会大于 avail——
///   溢出的处理交给外层（裁剪/滚动），布局层不替它决定。
pub fn resolve(tracks: []const Track, avail: f32, gap: f32, naturals: []const f32, out: []f32) f32 {
    const n = tracks.len;
    if (n == 0) return 0;
    std.debug.assert(out.len >= n);
    const gaps: f32 = if (n > 1) gap * @as(f32, @floatFromInt(n - 1)) else 0;

    var base: f32 = 0;
    var fr_sum: f32 = 0;
    var auto_count: usize = 0;
    for (tracks, 0..) |t, i| switch (t) {
        .fixed => |v| base += @max(0, v),
        .fr => |w| if (w > 0) {
            fr_sum += w;
        },
        .auto => {
            auto_count += 1;
            base += if (i < naturals.len) @max(0, naturals[i]) else 0;
        },
    };

    var leftover = avail - (base + gaps);
    if (leftover < 0) leftover = 0;

    var fr_unit: f32 = 0;
    var auto_extra: f32 = 0;
    if (fr_sum > 0) {
        fr_unit = leftover / fr_sum;
    } else if (auto_count > 0) {
        auto_extra = leftover / @as(f32, @floatFromInt(auto_count));
    }

    var total: f32 = gaps;
    for (tracks, 0..) |t, i| {
        const v: f32 = switch (t) {
            .fixed => |v| @max(0, v),
            .fr => |w| if (fr_sum > 0 and w > 0) fr_unit * w else 0,
            .auto => blk: {
                const nat = if (i < naturals.len) @max(0, naturals[i]) else 0;
                break :blk nat + auto_extra;
            },
        };
        out[i] = v;
        total += v;
    }
    return total;
}

/// 流式落位：`specs[i]` 非 null = 这个格子钉死在给定位置，null = 自动填。
///
/// 自动填的规则：**按顺序填最早的空位**（从第 0 行第 0 列开始扫），
/// 跨行跨列的占用也算被占。这样"先声明两张钉死的卡片、再补自动的"不会打架，
/// 钉死的块和自动流之间也不会互相留下空档。
pub fn autoPlace(specs: []const ?Cell, cols: usize, out: []Cell) void {
    const n = specs.len;
    std.debug.assert(out.len >= n);
    if (cols == 0) return;

    var occupied = std.mem.zeroes([64]u64);

    for (specs, 0..) |s, i| {
        if (s) |cell| {
            out[i] = cell;
            occupy(&occupied, cell, cols);
            continue;
        }
        // 从第一行开始找最早的连续空位（跨列时要求整段都空）
        outer: for (0..64) |r| {
            for (0..cols) |c| {
                if (!isFree(&occupied, r, c, cols)) continue;
                const cell = Cell{ .col = c, .row = r };
                out[i] = cell;
                occupy(&occupied, cell, cols);
                break :outer;
            }
        }
    }
}

fn occupy(occ: *[64]u64, cell: Cell, cols: usize) void {
    const span_c = @max(1, cell.col_span);
    const span_r = @max(1, cell.row_span);
    var r = cell.row;
    var k: usize = 0;
    while (k < span_r and r < 64) : (k += 1) {
        var c = cell.col;
        var m: usize = 0;
        while (m < span_c and c < cols and c < 64) : (m += 1) {
            occ[r] |= @as(u64, 1) << @intCast(c);
            c += 1;
        }
        r += 1;
    }
}

fn isFree(occ: *const [64]u64, row: usize, col: usize, cols: usize) bool {
    if (row >= 64) return true; // 行数溢出：当作没占用，别死循环
    if (col >= cols or col >= 64) return false;
    return (occ[row] & (@as(u64, 1) << @intCast(col))) == 0;
}

test "grid.resolve：fixed + 两个 fr 按权重分剩余" {
    const tracks = [_]Track{ .{ .fixed = 100 }, .{ .fr = 1 }, .{ .fr = 1 } };
    var out: [3]f32 = undefined;
    // 300 宽、gap 10×2=20，剩 180 两档各 90
    const total = resolve(&tracks, 300, 10, &.{}, &out);
    try std.testing.expectApproxEqAbs(@as(f32, 100), out[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 90), out[1], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 90), out[2], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 300), total, 0.01);
}

test "grid.resolve：auto 有 fr 时只占自然尺寸" {
    const tracks = [_]Track{ .auto, .{ .fr = 1 } };
    var out: [2]f32 = undefined;
    const nat = [_]f32{30};
    _ = resolve(&tracks, 200, 0, &nat, &out);
    try std.testing.expectApproxEqAbs(@as(f32, 30), out[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 170), out[1], 0.01);
}

test "grid.resolve：只有 auto 时剩余平分（至少撑满）" {
    const tracks = [_]Track{ .auto, .auto };
    var out: [2]f32 = undefined;
    const nat = [_]f32{ 30, 0 };
    _ = resolve(&tracks, 200, 0, &nat, &out);
    try std.testing.expectApproxEqAbs(@as(f32, 115), out[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 85), out[1], 0.01);
}

test "grid.resolve：内容撑爆时不压缩，按自然尺寸溢出" {
    const tracks = [_]Track{ .auto, .{ .fixed = 200 } };
    var out: [2]f32 = undefined;
    const nat = [_]f32{300};
    const total = resolve(&tracks, 100, 0, &nat, &out);
    try std.testing.expectApproxEqAbs(@as(f32, 500), total, 0.01);
    // 溢出时 fr 单位是 0，不会算出负数
    const tracks2 = [_]Track{ .{ .fixed = 400 }, .{ .fr = 1 } };
    var out2: [2]f32 = undefined;
    _ = resolve(&tracks2, 100, 0, &.{}, &out2);
    try std.testing.expectApproxEqAbs(@as(f32, 0), out2[1], 0.01);
}

test "grid.autoPlace：自动流式排布，满行换行" {
    const specs = [_]?Cell{ null, null, null };
    var out: [3]Cell = undefined;
    autoPlace(&specs, 2, &out);
    try std.testing.expectEqual(@as(usize, 0), out[0].col);
    try std.testing.expectEqual(@as(usize, 0), out[0].row);
    try std.testing.expectEqual(@as(usize, 1), out[1].col);
    try std.testing.expectEqual(@as(usize, 0), out[1].row);
    try std.testing.expectEqual(@as(usize, 0), out[2].col);
    try std.testing.expectEqual(@as(usize, 1), out[2].row);
}

test "grid.autoPlace：钉死的格子占位，自动填的跳过它" {
    // 2 列：第 0 行第 1 列被钉死，那么第一个自动的落到 (0,0)，第二个填最早的 (1,0)
    const specs = [_]?Cell{ .{ .col = 1, .row = 0 }, null, null };
    var out: [3]Cell = undefined;
    autoPlace(&specs, 2, &out);
    try std.testing.expectEqual(@as(usize, 1), out[0].col);
    try std.testing.expectEqual(@as(usize, 0), out[1].col);
    try std.testing.expectEqual(@as(usize, 0), out[1].row);
    try std.testing.expectEqual(@as(usize, 0), out[2].col);
    try std.testing.expectEqual(@as(usize, 1), out[2].row);
}

test "grid.autoPlace：跨列占位也会被跳过" {
    // 2 列：(0,0) 跨 2 列 → 下一个自动的必须换到第 1 行
    const specs = [_]?Cell{ .{ .col = 0, .row = 0, .col_span = 2 }, null };
    var out: [2]Cell = undefined;
    autoPlace(&specs, 2, &out);
    try std.testing.expectEqual(@as(usize, 1), out[1].row);
    try std.testing.expectEqual(@as(usize, 0), out[1].col);
}
