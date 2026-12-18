//! 简化布局：单轴 flex（自研，不引入 Yoga）+ 网格（`grid.zig` 的轨道求解）+ 流内绝对定位。
//!
//! flex 子集：单主轴（row / column）、padding、gap、grow、交叉轴对齐
//! （start / center / end / stretch）、固定尺寸与内容撑开、主轴自动外边距。
//! grid：fixed / fr / auto 三档轨道、行列 gap、跨行跨列、自动流式落位。
//! 定位：`pos = .absolute` 的子不参与父级排布，按 inset 贴父容器（padding 框）。
//!
//! 约定：容器宽度 = 父给可用宽（或 style.width）；容器高度 = 内容高（或 style.height）。
const std = @import("std");
/// 轨道求解在 `grid.zig`（纯函数、带测试）；对外暴露成 `layout.grid.Track`
pub const grid = @import("grid.zig");

pub const Axis = enum { row, column };
pub const Align = enum { start, center, end, stretch };
/// 容器排布方式
pub const Display = enum { flex, grid };
/// 流内定位：flow 参与父级排布；absolute 不参与，按 inset 贴父容器
pub const Pos = enum { flow, absolute };

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
};

pub const Size = struct { w: f32 = 0, h: f32 = 0 };

/// 四边偏移：null = 该边不钉（和 CSS 的 auto 一个意思）
pub const Inset = struct {
    left: ?f32 = null,
    top: ?f32 = null,
    right: ?f32 = null,
    bottom: ?f32 = null,
};

/// measure(ctx, box, max_w) → 该 box 在给定宽度下需要的高度（文本折行用）
pub const MeasureFn = *const fn (ctx: ?*anyopaque, box: *Box, max_w: f32) f32;

pub const Style = struct {
    axis: Axis = .column,
    /// 左 / 上 / 右 / 下
    pad: [4]f32 = .{ 0, 0, 0, 0 },
    gap: f32 = 0,
    /// 主轴上的多余空间怎么分（目前只实现 start；grow 已能吃掉剩余）
    main_align: Align = .start,
    cross_align: Align = .stretch,
    width: ?f32 = null,
    height: ?f32 = null,
    /// >0 时参与父容器的剩余空间分配
    grow: f32 = 0,

    // ---- 第三十二批：网格 ----
    display: Display = .flex,
    /// 列 / 行轨道。cols 为空 = 单列 auto。rows 不够长时后面按 auto 补。
    cols: []const grid.Track = &.{},
    rows: []const grid.Track = &.{},
    /// 两向间距；null 表示都用 `gap`
    gap_x: ?f32 = null,
    gap_y: ?f32 = null,
    /// 自己在**父 grid** 里的格子；col = null 表示自动流式落位
    col: ?usize = null,
    row: ?usize = null,
    col_span: usize = 1,
    row_span: usize = 1,

    // ---- 第三十二批：定位与自动外边距 ----
    pos: Pos = .flow,
    inset: Inset = .{},
    /// 主轴"自动外边距"：吃掉前面的剩余空间（把按钮推到最右 / 最下）。
    /// 多个子都标了就把剩余空间平分给它们，行为和 CSS 的 margin: auto 一致。
    margin_auto: bool = false,
};

pub const Box = struct {
    style: Style = .{},
    /// 叶子内容尺寸（图标之类；文本由 measure 决定高度）
    intrinsic: Size = .{ .w = 0, .h = 0 },
    measure: ?MeasureFn = null,
    /// measure 的上下文（scene 里挂 Text 实例）
    ctx: ?*anyopaque = null,
    rect: Rect = .{},
    children: []*Box = &.{},
};

/// 布局入口：把 root 的 rect 定下来，并递归定位所有子节点。
/// avail_w 通常是窗口客户区宽；root 自己若没写 width，就吃满 avail_w。
pub fn solve(root: *Box, avail_w: f32) void {
    _ = place(root, avail_w, 0, 0, null, null);
}

fn place(b: *Box, avail_w: f32, x: f32, y: f32, force_h: ?f32, force_w: ?f32) f32 {
    const st = b.style;
    const pad = st.pad;

    // ---- 自身宽度 ----
    var w: f32 = undefined;
    if (st.width) |ww| {
        w = ww;
    } else if (force_w) |fw| {
        // 网格单元格：宽度由轨道给定，叶子也得吃满（否则 40px 的标签在 200px 的格里只占 40）
        w = fw;
    } else if (b.children.len == 0) {
        w = @min(avail_w, b.intrinsic.w);
    } else {
        w = avail_w;
    }
    const inner_w = @max(0, w - pad[0] - pad[2]);

    // ---- 叶子 ----
    if (b.children.len == 0) {
        var h: f32 = st.height orelse force_h orelse b.intrinsic.h;
        if (b.measure) |m| {
            if (st.height == null and force_h == null) h = m(b.ctx, b, inner_w);
        }
        b.rect = .{ .x = x, .y = y, .w = w, .h = h };
        return h;
    }

    // ---- 网格：按轨道摆，不走进下面的单轴逻辑 ----
    if (st.display == .grid) return placeGrid(b, w, inner_w, x, y, force_h);

    const is_row = st.axis == .row;
    const h_total: ?f32 = st.height orelse force_h;
    const inner_h_fixed: ?f32 = if (h_total) |hh| @max(0, hh - pad[1] - pad[3]) else null;

    // 只有 `pos == .flow` 的子参与排布；absolute 的等父级内容框定下来再贴边。
    // 这两张表定长 64：一屏里一个容器超过 64 个子本来就该拆分了。
    var flow: [64]*Box = undefined;
    var abs: [64]*Box = undefined;
    var fn_: usize = 0;
    var an: usize = 0;
    for (b.children) |c| {
        if (c.style.pos == .absolute) {
            if (an < abs.len) {
                abs[an] = c;
                an += 1;
            }
        } else if (fn_ < flow.len) {
            flow[fn_] = c;
            fn_ += 1;
        }
    }
    const n = fn_;
    var grow_sum: f32 = 0;
    for (flow[0..n]) |c| grow_sum += c.style.grow;

    var cross_max: f32 = 0;
    var content_h: f32 = 0;

    if (is_row) {
        // ---- row：主轴 = 宽 ----
        var main_used: f32 = 0;
        for (flow[0..n], 0..) |c, i| {
            main_used += childMainWidth(c);
            if (i + 1 < n) main_used += st.gap;
        }
        var grow_unit: f32 = 0;
        if (grow_sum > 0) {
            const free = inner_w - main_used;
            if (free > 0) grow_unit = free / grow_sum;
        }
        // 主轴自动外边距：和 main_align 互斥（有 grow 子时也不参与，剩余已分完）
        var auto_cnt: usize = 0;
        var auto_unit: f32 = 0;
        if (grow_sum == 0) {
            for (flow[0..n]) |c| {
                if (c.style.margin_auto) auto_cnt += 1;
            }
            const free = inner_w - main_used;
            if (auto_cnt > 0 and free > 0) auto_unit = free / @as(f32, @floatFromInt(auto_cnt));
        }

        var cursor: f32 = pad[0];
        // 主轴对齐：没有 grow / 自动外边距时，剩余空间按 main_align 摆放
        if (grow_sum == 0 and auto_cnt == 0 and inner_w > main_used) {
            switch (st.main_align) {
                .center => cursor += (inner_w - main_used) * 0.5,
                .end => cursor += inner_w - main_used,
                else => {},
            }
        }
        var cross_list: [64]struct { b: *Box, cross: f32 } = undefined;
        const plen = @min(n, cross_list.len);
        for (flow[0..plen], 0..) |c, i| {
            var cw = childMainWidth(c);
            if (grow_unit > 0 and c.style.grow > 0) cw += grow_unit * c.style.grow;
            cw = @max(0, cw);
            if (auto_unit > 0 and c.style.margin_auto) cursor += auto_unit;
            const ch = place(c, cw, x + cursor, y + pad[1], null, cw);
            cross_list[i] = .{ .b = c, .cross = ch };
            cross_max = @max(cross_max, ch);
            cursor += cw + st.gap;
        }

        // 交叉轴（高）对齐
        const avail_h = inner_h_fixed orelse cross_max;
        var i: usize = 0;
        while (i < plen) : (i += 1) {
            const e = cross_list[i];
            const target_h = if (st.cross_align == .stretch) avail_h else e.cross;
            var dy: f32 = 0;
            switch (st.cross_align) {
                .start, .stretch => dy = 0,
                .center => dy = (avail_h - target_h) * 0.5,
                .end => dy = avail_h - target_h,
            }
            if (e.b.children.len == 0) {
                e.b.rect.h = target_h;
                e.b.rect.y = y + pad[1] + dy;
            } else if (target_h != e.cross) {
                // 容器子被交叉轴撑高：按新高度重排它内部（否则卡片只有内容高）
                _ = place(e.b, e.b.rect.w, e.b.rect.x, y + pad[1] + dy, target_h, null);
            } else if (dy != 0) {
                // 只挪了根的 rect、子孙还停在旧 y 上，会整体偏一截
                // （合成串当初就这么比正文高 10px）。dy 变了就整棵重摆。
                _ = place(e.b, e.b.rect.w, e.b.rect.x, y + pad[1] + dy, null, null);
            } else {
                e.b.rect.y = y + pad[1];
            }
        }
        content_h = pad[1] + cross_max + pad[3];
    } else {
        // ---- column：主轴 = 高（内容撑开，容器有固定高时才分配 grow）----
        var cursor: f32 = pad[1];
        for (flow[0..n]) |c| {
            const cw = childCrossWidth(c, inner_w, st.cross_align);
            const ch = place(c, @min(inner_w, cw), x + pad[0], y + cursor, null, null);
            cross_max = @max(cross_max, cw);
            cursor += ch + st.gap;
        }
        var content_h_local: f32 = cursor - st.gap + pad[3];
        if (content_h < 0) content_h = 0;

        if (inner_h_fixed) |ih| {
            if (grow_sum > 0) {
                // 第二趟：把剩余高度按 grow 分给 grow 子，其余保持内容高
                const gaps_total = if (n > 1) st.gap * @as(f32, @floatFromInt(n - 1)) else 0;
                var used: f32 = gaps_total;
                for (flow[0..n]) |c| {
                    if (c.style.grow <= 0) used += c.rect.h;
                }
                const free = ih - used;
                if (free > 0) {
                    cursor = pad[1];
                    for (flow[0..n]) |c| {
                        const cw = childCrossWidth(c, inner_w, st.cross_align);
                        // 关键：grow 子拿到的是"可分给 grow 子的总量按权重摊"，不是"自己的内容高 + 剩余"。
                        // 后者会让 rect 底边越过父框（详情页选集列表就这么溢出 378px，最后几集被窗口直接裁掉）。
                        // 内容比这个高时由子自己滚动（scroll_y + clips）来展示，不是靠撑破父框。
                        const ch_h = if (c.style.grow > 0) free * (c.style.grow / grow_sum) else c.rect.h;
                        const ch = place(c, @min(inner_w, cw), x + pad[0], y + cursor, ch_h, null);
                        cursor += ch + st.gap;
                    }
                    content_h_local = ih + pad[1] + pad[3];
                } else {
                    // 非 grow 子已经吃满甚至超出父高：留给 grow 子的只剩 0，给个下限免得算出负数高
                    const avail = @max(0, ih - used);
                    cursor = pad[1];
                    for (flow[0..n]) |c| {
                        const cw = childCrossWidth(c, inner_w, st.cross_align);
                        const ch_h = if (c.style.grow > 0) avail * (c.style.grow / grow_sum) else c.rect.h;
                        const ch = place(c, @min(inner_w, cw), x + pad[0], y + cursor, ch_h, null);
                        cursor += ch + st.gap;
                    }
                    content_h_local = ih + pad[1] + pad[3];
                }
            } else {
                // 主轴自动外边距（纵向）：固定高的容器里把某几块往下推
                var auto_cnt: usize = 0;
                for (flow[0..n]) |c| {
                    if (c.style.margin_auto) auto_cnt += 1;
                }
                if (auto_cnt > 0) {
                    const used = content_h_local - pad[1] - pad[3];
                    const free = ih - used;
                    if (free > 0) {
                        const unit = free / @as(f32, @floatFromInt(auto_cnt));
                        var dy: f32 = 0;
                        cursor = pad[1];
                        for (flow[0..n]) |c| {
                            const cw = childCrossWidth(c, inner_w, st.cross_align);
                            const ch = place(c, @min(inner_w, cw), x + pad[0], y + cursor + dy, c.rect.h, null);
                            if (c.style.margin_auto) dy += unit;
                            cursor += ch + st.gap;
                        }
                        content_h_local = ih + pad[1] + pad[3];
                    }
                }
            }
        }
        content_h = content_h_local;

        // 交叉轴（宽）对齐：stretch 或容器子已由 childCrossWidth 处理
        var i: usize = 0;
        while (i < n and i < 64) : (i += 1) {
            const c = flow[i];
            const target_w = if (c.style.width) |v| v else if (st.cross_align == .stretch) inner_w else @min(inner_w, childCrossWidth(c, inner_w, st.cross_align));
            var dx: f32 = 0;
            switch (st.cross_align) {
                .start, .stretch => dx = 0,
                .center => dx = (inner_w - target_w) * 0.5,
                .end => dx = inner_w - target_w,
            }
            if (c.children.len == 0) {
                if (target_w != c.rect.w) c.rect.w = target_w;
                c.rect.x = x + pad[0] + dx;
            } else if (dx != 0) {
                // 同上：横向对齐量变了，容器内的子孙也得跟着重摆
                _ = place(c, target_w, x + pad[0] + dx, c.rect.y, null, null);
            } else {
                c.rect.x = x + pad[0] + dx;
            }
        }
    }

    const h: f32 = h_total orelse content_h;
    b.rect = .{ .x = x, .y = y, .w = w, .h = h };

    // 流内绝对定位：贴父容器的 padding 框（内高未知就用刚算出来的内容高）
    for (abs[0..an]) |c| placeAbsolute(c, inner_w, inner_h_fixed orelse content_h, x + pad[0], y + pad[1]);
    return h;
}

/// 网格容器：列宽 → 量高 → 行高 → 正式摆放。
/// 轨道求解全在 `grid.zig`（纯函数、带测试），这里只做"拿结果摆人"。
fn placeGrid(b: *Box, w: f32, inner_w: f32, x: f32, y: f32, force_h: ?f32) f32 {
    const st = b.style;
    const pad = st.pad;
    const gap_x = st.gap_x orelse st.gap;
    const gap_y = st.gap_y orelse st.gap;

    const fallback_cols = [_]grid.Track{.auto};
    const tracks = if (st.cols.len > 0) st.cols else fallback_cols[0..];
    const cols = tracks.len;

    // 1) 落位：absolute 子不占格，其余先算格子（钉死的照给，没给的自动填）
    var specs: [64]?grid.Cell = undefined;
    var kids: [64]*Box = undefined;
    var abs_kids: [64]*Box = undefined;
    var n: usize = 0;
    var an: usize = 0;
    for (b.children) |c| {
        if (c.style.pos == .absolute) {
            if (an < abs_kids.len) {
                abs_kids[an] = c;
                an += 1;
            }
            continue;
        }
        if (n >= kids.len) break;
        kids[n] = c;
        specs[n] = if (c.style.col) |col| grid.Cell{
            .col = @min(col, cols - 1),
            .row = c.style.row orelse 0,
            .col_span = @max(1, c.style.col_span),
            .row_span = @max(1, c.style.row_span),
        } else null;
        n += 1;
    }
    var cells: [64]grid.Cell = undefined;
    grid.autoPlace(specs[0..n], cols, cells[0..n]);

    // 2) 列宽：auto 档的自然宽 = 该列里最宽的那个子（容器子没有自然宽，按 0 算）
    var col_nat = std.mem.zeroes([64]f32);
    for (0..n) |i| {
        const c = kids[i];
        const nat = c.style.width orelse if (c.children.len == 0) c.intrinsic.w else 0;
        const ci = cells[i].col;
        if (ci < 64) col_nat[ci] = @max(col_nat[ci], nat);
    }
    var col_w = std.mem.zeroes([64]f32);
    _ = grid.resolve(tracks, inner_w, gap_x, col_nat[0..cols], col_w[0..cols]);

    // 3) 第一趟：列宽已知，只量每格的高（行高还不知道，先按 0 摆，高不看 y）
    var row_nat = std.mem.zeroes([64]f32);
    var rows_needed: usize = 1;
    for (0..n) |i| {
        const cell = cells[i];
        const cw = trackSpan(cell.col, cell.col_span, col_w[0..cols], cols, gap_x);
        const cx = trackOffset(cell.col, col_w[0..cols], cols, gap_x);
        const hh = place(kids[i], cw, x + pad[0] + cx, y + pad[1], null, cw);
        const rs = @max(1, cell.row_span);
        if (cell.row < 64) row_nat[cell.row] = @max(row_nat[cell.row], hh / @as(f32, @floatFromInt(rs)));
        rows_needed = @max(rows_needed, cell.row + rs);
    }
    if (st.rows.len > rows_needed) rows_needed = st.rows.len;
    if (rows_needed > 64) rows_needed = 64;

    // 4) 行高：写了 rows 的用它，没写的补 auto；容器有固定高时 fr 行分剩余
    var rbuf: [64]grid.Track = undefined;
    for (0..rows_needed) |r| rbuf[r] = if (r < st.rows.len) st.rows[r] else .auto;
    const h_total: ?f32 = st.height orelse force_h;
    const avail_rows: f32 = if (h_total != null) @max(0, h_total.? - pad[1] - pad[3]) else blk: {
        var sum: f32 = 0;
        for (0..rows_needed) |r| sum += row_nat[r];
        if (rows_needed > 1) sum += gap_y * @as(f32, @floatFromInt(rows_needed - 1));
        break :blk sum;
    };
    var row_h = std.mem.zeroes([64]f32);
    const rows_total = grid.resolve(rbuf[0..rows_needed], avail_rows, gap_y, row_nat[0..rows_needed], row_h[0..rows_needed]);

    // 5) 正式摆放：格内默认撑满（和 flex 的 cross_align = stretch 同口径），
    //    写了 height 的按自己的来。
    for (0..n) |i| {
        const c = kids[i];
        const cell = cells[i];
        const cw = trackSpan(cell.col, cell.col_span, col_w[0..cols], cols, gap_x);
        const cx = trackOffset(cell.col, col_w[0..cols], cols, gap_x);
        const ch = trackSpan(cell.row, cell.row_span, row_h[0..rows_needed], rows_needed, gap_y);
        const cy = trackOffset(cell.row, row_h[0..rows_needed], rows_needed, gap_y);
        _ = place(c, cw, x + pad[0] + cx, y + pad[1] + cy, if (c.style.height != null) null else ch, cw);
    }

    const content_h = pad[1] + rows_total + pad[3];
    const h: f32 = h_total orelse content_h;
    b.rect = .{ .x = x, .y = y, .w = w, .h = h };

    for (abs_kids[0..an]) |c| placeAbsolute(c, inner_w, h_total orelse content_h, x + pad[0], y + pad[1]);
    return h;
}

/// 第 start 条轨道之前的累计偏移（含中间的 gap）
fn trackOffset(start: usize, sizes: []const f32, total: usize, gap: f32) f32 {
    var off: f32 = 0;
    var i: usize = 0;
    while (i < start and i < total) : (i += 1) off += sizes[i] + gap;
    return off;
}

/// 从第 start 条轨道跨 span 条的总长（含中间的 gap）
fn trackSpan(start: usize, span: usize, sizes: []const f32, total: usize, gap: f32) f32 {
    const sp = @max(1, span);
    var sum: f32 = 0;
    var k: usize = 0;
    while (k < sp) : (k += 1) {
        const i = start + k;
        if (i < total) sum += sizes[i];
        if (k + 1 < sp) sum += gap;
    }
    return sum;
}

/// 流内绝对定位：宽度/高度按 inset 与自身尺寸推，缺边就贴另一边。
fn placeAbsolute(c: *Box, inner_w: f32, inner_h: f32, px: f32, py: f32) void {
    const st = c.style;
    const ins = st.inset;
    var w: f32 = if (st.width) |v| v else measureW(c);
    if (ins.left != null and ins.right != null and st.width == null) w = @max(0, inner_w - ins.left.? - ins.right.?);
    var h: f32 = if (st.height) |v| v else measureH(c);
    if (ins.top != null and ins.bottom != null and st.height == null) h = @max(0, inner_h - ins.top.? - ins.bottom.?);

    const ax: f32 = if (ins.left) |l| px + l else if (ins.right) |r| px + inner_w - r - w else px;
    const ay: f32 = if (ins.top) |t| py + t else if (ins.bottom) |bt| py + inner_h - bt - h else py;
    _ = place(c, w, ax, ay, h, w);
}

/// 子树自然宽（没有显式 width 时用）：叶子取 measure 出来的 intrinsic，
/// 容器按主轴累加 / 交叉轴取最大，再加自己的 padding。
fn measureW(c: *Box) f32 {
    const st = c.style;
    if (st.width) |v| return v;
    if (c.children.len == 0) return c.intrinsic.w;
    var inner: f32 = 0;
    if (st.axis == .row) {
        for (c.children, 0..) |k, i| {
            inner += measureW(k);
            if (i + 1 < c.children.len) inner += st.gap;
        }
    } else {
        for (c.children) |k| inner = @max(inner, measureW(k));
    }
    return inner + st.pad[0] + st.pad[2];
}

fn measureH(c: *Box) f32 {
    const st = c.style;
    if (st.height) |v| return v;
    if (c.children.len == 0) return c.intrinsic.h;
    var inner: f32 = 0;
    if (st.axis == .column) {
        for (c.children, 0..) |k, i| {
            inner += measureH(k);
            if (i + 1 < c.children.len) inner += st.gap;
        }
    } else {
        for (c.children) |k| inner = @max(inner, measureH(k));
    }
    return inner + st.pad[1] + st.pad[3];
}

fn childMainWidth(c: *Box) f32 {
    if (c.style.width) |v| return v;
    // 有 grow 的容器按 0 起算，剩余空间由 grow 分；没 grow 的容器按内容量
    if (c.style.grow > 0) return 0;
    if (c.children.len == 0) return c.intrinsic.w;
    return measureW(c);
}

fn childCrossWidth(c: *Box, inner_w: f32, cross: Align) f32 {
    // 显式宽度优先于 stretch（否则固定尺寸的图标会被拉满整行）
    if (c.style.width) |v| return v;
    if (cross == .stretch) return inner_w;
    if (c.children.len == 0) return if (c.intrinsic.w > 0) c.intrinsic.w else inner_w;
    return inner_w;
}

test "grow 子内容高出父容器时被压到剩余高，不许撑破父框" {
    var root: Box = .{};
    root.style = .{ .axis = .column, .width = 400, .height = 720 };

    var top: Box = .{};
    top.style = .{ .axis = .column, .height = 391 };

    var rows: [8]Box = undefined;
    var ptrs: [8]*Box = undefined;
    for (0..8) |i| {
        rows[i] = .{ .style = .{ .axis = .column, .height = 40 } };
        ptrs[i] = &rows[i];
    }

    var list: Box = .{};
    list.style = .{ .axis = .column, .grow = 1, .gap = 6 };
    list.children = &ptrs;

    var kids = [_]*Box{ &top, &list };
    root.children = &kids;

    solve(&root, 400);
    // 剩余 = 720 - 391 = 329；列表内容 8*40+7*6 = 362 比它高，
    // 旧逻辑会给出「内容高 + 剩余」= 691，底边顶到 1082，直接被窗口裁掉。
    try std.testing.expectApproxEqAbs(@as(f32, 329), list.rect.h, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 720), list.rect.y + list.rect.h, 0.01);
}

test "剩余空间富余时 grow 子仍按权重吃满，不被内容高限制" {
    var root: Box = .{};
    root.style = .{ .axis = .column, .width = 400, .height = 720 };

    var top: Box = .{};
    top.style = .{ .axis = .column, .height = 120 };

    var a: Box = .{ .intrinsic = .{ .w = 0, .h = 40 } };
    a.style = .{ .axis = .column, .grow = 1 };
    var b: Box = .{ .intrinsic = .{ .w = 0, .h = 40 } };
    b.style = .{ .axis = .column, .grow = 1 };

    var kids = [_]*Box{ &top, &a, &b };
    root.children = &kids;

    solve(&root, 400);
    // 剩余 600 按 1:1 分，各 300，而不是各 40
    try std.testing.expectApproxEqAbs(@as(f32, 300), a.rect.h, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 300), b.rect.h, 0.01);
}

test "grid：两列（auto + fr）按最宽标签对齐，行高按内容" {
    var root: Box = .{};
    root.style = .{
        .display = .grid,
        .width = 300,
        .pad = .{ 10, 10, 10, 10 },
        .gap = 8,
        .cols = &.{ .auto, .{ .fr = 1 } },
    };

    var l1: Box = .{ .intrinsic = .{ .w = 40, .h = 20 } };
    var v1: Box = .{ .intrinsic = .{ .w = 100, .h = 20 } };
    var l2: Box = .{ .intrinsic = .{ .w = 60, .h = 20 } };
    var v2: Box = .{ .intrinsic = .{ .w = 100, .h = 20 } };
    var kids = [_]*Box{ &l1, &v1, &l2, &v2 };
    root.children = &kids;

    solve(&root, 300);
    // 内宽 280，gap 8：auto 列 = 最宽标签 60，fr 列吃 280 - 60 - 8 = 212
    try std.testing.expectApproxEqAbs(@as(f32, 60), l1.rect.w, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 212), v1.rect.w, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 10), l1.rect.x, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 78), v1.rect.x, 0.01);
    // 第二行往下 20 + 8
    try std.testing.expectApproxEqAbs(@as(f32, 38), l2.rect.y, 0.01);
    // 容器高 = pad + 两行内容 + gap
    try std.testing.expectApproxEqAbs(@as(f32, 68), root.rect.h, 0.01);
}

test "grid：跨列占满整行，自动落位跳过它" {
    var root: Box = .{};
    root.style = .{
        .display = .grid,
        .width = 220,
        .gap = 10,
        .cols = &.{ .{ .fr = 1 }, .{ .fr = 1 } },
    };

    var banner: Box = .{ .intrinsic = .{ .w = 0, .h = 30 } };
    banner.style = .{ .col = 0, .row = 0, .col_span = 2 };
    var a: Box = .{ .intrinsic = .{ .w = 0, .h = 30 } };
    var b: Box = .{ .intrinsic = .{ .w = 0, .h = 30 } };
    var kids = [_]*Box{ &banner, &a, &b };
    root.children = &kids;

    solve(&root, 220);
    // 跨两列 = 220（gap 在同一个跨里不加）
    try std.testing.expectApproxEqAbs(@as(f32, 220), banner.rect.w, 0.01);
    // 两个自动子被挤到第 1 行
    try std.testing.expectApproxEqAbs(@as(f32, 40), a.rect.y, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 105), a.rect.w, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 115), b.rect.x, 0.01);
}

test "absolute：不参与主轴排布，按 inset 贴父容器" {
    var root: Box = .{};
    root.style = .{ .axis = .row, .width = 200, .height = 100, .pad = .{ 5, 5, 5, 5 } };

    var first: Box = .{ .intrinsic = .{ .w = 50, .h = 20 } };
    var badge: Box = .{ .intrinsic = .{ .w = 16, .h = 16 } };
    badge.style = .{ .pos = .absolute, .inset = .{ .right = 4, .top = 3 } };
    var last: Box = .{ .intrinsic = .{ .w = 30, .h = 20 } };
    var kids = [_]*Box{ &first, &badge, &last };
    root.children = &kids;

    solve(&root, 200);
    // 第一个子还在最左（ba dge 没占位）
    try std.testing.expectApproxEqAbs(@as(f32, 5), first.rect.x, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 55), last.rect.x, 0.01);
    // 角标贴右上：内框 190 宽、90 高 → x = 5 + 190 - 4 - 16
    try std.testing.expectApproxEqAbs(@as(f32, 175), badge.rect.x, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 8), badge.rect.y, 0.01);
}

test "margin_auto：把最后一个子推到最右" {
    var root: Box = .{};
    root.style = .{ .axis = .row, .width = 300, .pad = .{ 10, 0, 10, 0 } };

    var left: Box = .{ .intrinsic = .{ .w = 60, .h = 20 } };
    var right: Box = .{ .intrinsic = .{ .w = 40, .h = 20 } };
    right.style = .{ .margin_auto = true };
    var kids = [_]*Box{ &left, &right };
    root.children = &kids;

    solve(&root, 300);
    // 内宽 280：60 + 40，剩余 180 全给自动外边距 → 右边子落在 10 + 60 + 180
    try std.testing.expectApproxEqAbs(@as(f32, 250), right.rect.x, 0.01);
}

test "row 里没写 width 的容器子按内容宽摆放（不再算成 0 宽）" {
    var root: Box = .{};
    root.style = .{ .axis = .row, .width = 400, .pad = .{ 10, 0, 10, 0 } };

    var title: Box = .{ .intrinsic = .{ .w = 60, .h = 20 } };
    // "按钮"：左右各 10 padding + 40 宽的字 = 60
    var btn_label: Box = .{ .intrinsic = .{ .w = 40, .h = 16 } };
    var btn_kids = [_]*Box{&btn_label};
    var btn: Box = .{ .style = .{ .axis = .row, .pad = .{ 10, 0, 10, 0 }, .margin_auto = true }, .children = &btn_kids };
    var kids = [_]*Box{ &title, &btn };
    root.children = &kids;

    solve(&root, 400);
    // 内宽 380：标题 60 + 按钮 60，剩余 260 给自动外边距
    try std.testing.expectApproxEqAbs(@as(f32, 60), btn.rect.w, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 330), btn.rect.x, 0.01);
    // 右边缘正好贴住内框右边（10 + 380）
    try std.testing.expectApproxEqAbs(@as(f32, 390), btn.rect.x + btn.rect.w, 0.01);
}

test "absolute 容器子按内容算宽，右贴边不越界" {
    var root: Box = .{};
    root.style = .{ .axis = .column, .width = 200, .height = 100, .pad = .{ 5, 5, 5, 5 } };

    var badge_text: Box = .{ .intrinsic = .{ .w = 30, .h = 12 } };
    var badge_kids = [_]*Box{&badge_text};
    var badge: Box = .{
        .style = .{ .axis = .row, .pad = .{ 8, 0, 8, 0 }, .pos = .absolute, .inset = .{ .right = 4, .top = 3 } },
        .children = &badge_kids,
    };
    var kids = [_]*Box{&badge};
    root.children = &kids;

    solve(&root, 200);
    // 宽 = 8 + 30 + 8 = 46；内框 190 → x = 5 + 190 - 4 - 46
    try std.testing.expectApproxEqAbs(@as(f32, 46), badge.rect.w, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 145), badge.rect.x, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 8), badge.rect.y, 0.01);
}

comptime {
    std.debug.assert(@sizeOf(Rect) == 16);
}
