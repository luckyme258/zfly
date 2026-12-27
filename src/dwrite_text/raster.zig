//! 字形轮廓光栅化（P3）：拿 GGO_NATIVE 的 TrueType **未 hinting** 轮廓（字体单位），
//! 自己展平成折线，再用「扫描线 + 精确横向覆盖」算覆盖率。
//!
//! 为什么不用 DirectWrite：目标只是"去掉 GDI 的 grid-fit 和 0..64 量化"这两条，
//! 自绘这条路不碰 COM vtable（槽位错一格就崩进程），覆盖率还是连续的，
//! 而且 gamma / 相位都留在我们手里。
//!
//! 为什么不继续 4x 超采样：GDI 在 4x 尺寸下仍然会做网格适配，字重会被改写；
//! 而且 GGO_GRAY8 只有 0..64 级灰度，降采样后边缘是阶梯状的。未 hinting 的轮廓
//! 才是苹果那条路（2018 年之后它就是这么画的）。
//!
//! 光栅化精度：
//!   - 横向：解析式覆盖（一段跨度跨过像素边界时按面积拆分），不是点采样；
//!   - 纵向：每像素 16 条子扫描线（1/16 像素），13px 的字足够平滑；
//!   - 曲线：二次/三次贝塞尔按控制多边形长度自适应切成小线段（≈1px 一段）；
//!   - 填充规则：非零环绕（TrueType 的约定）。
const std = @import("std");

pub const Pt = struct { x: f32, y: f32 };

const Fixed = extern struct { fract: u16, value: i16 };
const PointFx = extern struct { x: Fixed, y: Fixed };
const PolyHeader = extern struct { cb: u32, dw_type: u32, start: PointFx };
const PolyCurve = extern struct { w_type: u16, cpfx: u16 };

const TT_PRIM_LINE: u16 = 1;
const TT_PRIM_QSPLINE: u16 = 2;
const TT_PRIM_CSPLINE: u16 = 3;

/// 纵向子扫描线数（1/16 像素）
const SUBS: usize = 16;
/// 曲线切分的目标段长（像素）
const FLAT_STEP_PX: f32 = 1.0;

comptime {
    std.debug.assert(@sizeOf(PointFx) == 8);
    std.debug.assert(@sizeOf(PolyHeader) == 16);
}

pub const Bitmap = struct {
    /// 相对 pen 的整数像素左边界（可能为负：字形有左侧伸出）
    left: i32,
    /// 相对基线的整数像素上边界（正 = 基线以上）
    top: i32,
    w: u32,
    h: u32,
    /// 覆盖率 0..255，调用方负责释放
    alpha: []u8,
};

/// ClearType 3x1 的覆盖率图：**三通道**，每像素 3 字节（R,G,B = 三个子像素各自的覆盖率）。
///
/// 与 `Bitmap` 的唯一区别是横向采样：一个像素切成三个 1/3 宽的窗口各自算覆盖，
/// 纵向仍然是 16 条子扫描线。清 Type 3x1 的语义就是"横向一个像素三个样本"，
/// 所以这里把解析式跨度的拆分从 1px 网格换成 1/3px 网格，其余一律不动。
pub const Bitmap3 = struct {
    left: i32,
    top: i32,
    w: u32,
    h: u32,
    /// 3 字节/像素（行优先、像素内 RGBA 只填 RGB），调用方负责释放
    rgb: []u8,
};

/// 展平 + 包围盒之后的一次性几何（`rasterize` / `rasterizeCt` 共用）
const Geom = struct {
    o: Outline,
    left: i32,
    top: i32,
    w: u32,
    h: u32,

    fn deinit(self: *Geom) void {
        self.o.pts.deinit(std.heap.page_allocator);
        self.o.starts.deinit(std.heap.page_allocator);
    }
};

inline fn fx(v: Fixed) f32 {
    return @as(f32, @floatFromInt(v.value)) + @as(f32, @floatFromInt(v.fract)) / 65536.0;
}

/// 展平后的轮廓：一条 pt 序列 + 每个 contour 的起点索引（每个 contour 隐式闭合）
const Outline = struct {
    pts: std.ArrayListUnmanaged(Pt) = .empty,
    starts: std.ArrayListUnmanaged(usize) = .empty,
    min_x: f32 = std.math.floatMax(f32),
    min_y: f32 = std.math.floatMax(f32),
    max_x: f32 = -std.math.floatMax(f32),
    max_y: f32 = -std.math.floatMax(f32),

    fn note(self: *Outline, p: Pt) void {
        self.min_x = @min(self.min_x, p.x);
        self.max_x = @max(self.max_x, p.x);
        self.min_y = @min(self.min_y, p.y);
        self.max_y = @max(self.max_y, p.y);
    }

    fn emit(self: *Outline, p: Pt) void {
        self.pts.append(std.heap.page_allocator, p) catch {};
    }
};

/// 轮廓在"给定缩放下的像素坐标"里的包围盒（诊断 / 自适应标定用）
pub const Bounds = struct { min_x: f32, min_y: f32, max_x: f32, max_y: f32 };

/// 只展平不算覆盖率，返回包围盒。`scale` 传 1.0 时得到的是字体原值（用来校准单位）。
pub fn outlineBounds(native: []const u8, scale: f32, shift: f32) !Bounds {
    var o = Outline{};
    defer o.pts.deinit(std.heap.page_allocator);
    defer o.starts.deinit(std.heap.page_allocator);
    try flatten(&o, native, scale, shift);
    if (o.pts.items.len < 3) return error.EmptyOutline;
    return .{ .min_x = o.min_x, .min_y = o.min_y, .max_x = o.max_x, .max_y = o.max_y };
}

/// 把整段 native 轮廓光栅成 1x 覆盖率图。
/// `scale` = 逻辑像素 / 字体单位（或 1/4 设备单位）；`shift` = 亚像素相位（向右为正）；
/// `expand` = 轮廓外扩量（逻辑像素，字干加粗用；0 = 按真实字重画）。
pub fn rasterize(native: []const u8, scale: f32, shift: f32, expand: f32) !Bitmap {
    var g = try buildGeom(native, scale, shift, expand);
    defer g.deinit();

    const alpha = try std.heap.page_allocator.alloc(u8, @as(usize, g.w) * g.h);
    errdefer std.heap.page_allocator.free(alpha);
    try fill(g.o, g.left, g.top, g.w, g.h, alpha, 1);

    return .{ .left = g.left, .top = g.top, .w = g.w, .h = g.h, .alpha = alpha };
}

/// 同一段轮廓的 ClearType 3x1 三通道覆盖率（横向 1/3 像素三个样本）。
/// 包围盒与 `rasterize` 完全一致（同一份 Geom），所以两套图集能共用同一个块位置。
pub fn rasterizeCt(native: []const u8, scale: f32, shift: f32, expand: f32) !Bitmap3 {
    var g = try buildGeom(native, scale, shift, expand);
    defer g.deinit();

    const rgb = try std.heap.page_allocator.alloc(u8, @as(usize, g.w) * g.h * 3);
    errdefer std.heap.page_allocator.free(rgb);
    try fill(g.o, g.left, g.top, g.w, g.h, rgb, 3);

    return .{ .left = g.left, .top = g.top, .w = g.w, .h = g.h, .rgb = rgb };
}

fn buildGeom(native: []const u8, scale: f32, shift: f32, expand: f32) !Geom {
    var o = Outline{};
    errdefer {
        o.pts.deinit(std.heap.page_allocator);
        o.starts.deinit(std.heap.page_allocator);
    }

    try flatten(&o, native, scale, shift);
    if (o.pts.items.len < 3) return error.EmptyOutline;
    if (expand > 0) {
        offsetAll(&o, expand);
        rebounds(&o);
    }

    const left: i32 = @intFromFloat(@floor(o.min_x));
    const top: i32 = @intFromFloat(@ceil(o.max_y));
    const bottom: i32 = @intFromFloat(@floor(o.min_y));
    const w: u32 = @intCast(@max(1, @as(i32, @intFromFloat(@ceil(o.max_x))) - left));
    const h: u32 = @intCast(@max(1, top - bottom));

    return .{ .o = o, .left = left, .top = top, .w = w, .h = h };
}

/// 把每个 contour 的顶点沿外法线推 `d` 像素（字干加粗的正确做法：动几何，不动 alpha）。
/// 外法线方向靠轮廓的有向面积定：面积为正（y 向下坐标系里顺时针）时取 -perp。
fn offsetAll(o: *Outline, d: f32) void {
    const pts = o.pts.items;
    for (o.starts.items, 0..) |start, ci| {
        const end = if (ci + 1 < o.starts.items.len) o.starts.items[ci + 1] else pts.len;
        if (end - start < 3) continue;
        var area: f32 = 0;
        var i = start;
        while (i < end) : (i += 1) {
            const a = pts[i];
            const b = if (i + 1 < end) pts[i + 1] else pts[start];
            area += a.x * b.y - b.x * a.y;
        }
        // 有向面积为正（y 向下坐标系里顺时针）时，perp(dy,-dx) 指向形状外侧
        const sign: f32 = if (area > 0) 1 else -1;
        var k = start;
        while (k < end) : (k += 1) {
            const cur = pts[k];
            const prev = if (k > start) pts[k - 1] else pts[end - 1];
            const nxt = if (k + 1 < end) pts[k + 1] else pts[start];
            var ax = cur.x - prev.x;
            var ay = cur.y - prev.y;
            const bx = nxt.x - cur.x;
            const by = nxt.y - cur.y;
            var la = @sqrt(ax * ax + ay * ay);
            if (la < 1e-6) {
                ax = bx;
                ay = by;
                la = @sqrt(bx * bx + by * by);
            }
            const lb = @sqrt(bx * bx + by * by);
            var nx: f32 = 0;
            var ny: f32 = 0;
            if (la >= 1e-6) {
                nx += ay / la;
                ny += -ax / la;
            }
            if (lb >= 1e-6) {
                nx += by / lb;
                ny += -bx / lb;
            }
            const ln = @sqrt(nx * nx + ny * ny);
            if (ln < 1e-6) continue;
            pts[k] = .{ .x = cur.x + sign * d * nx / ln, .y = cur.y + sign * d * ny / ln };
        }
    }
}

fn rebounds(o: *Outline) void {
    o.min_x = std.math.floatMax(f32);
    o.min_y = std.math.floatMax(f32);
    o.max_x = -std.math.floatMax(f32);
    o.max_y = -std.math.floatMax(f32);
    for (o.pts.items) |p| o.note(p);
}

/// 解析 TTPOLYGONHEADER + TTPOLYCURVE 序列，展平进 `o`。
fn flatten(o: *Outline, native: []const u8, scale: f32, shift: f32) !void {
    var off: usize = 0;
    while (off + @sizeOf(PolyHeader) <= native.len) {
        const hdr: *const PolyHeader = @ptrCast(@alignCast(native.ptr + off));
        const cb: usize = hdr.cb;
        if (cb < @sizeOf(PolyHeader) or off + cb > native.len) break;

        o.starts.append(std.heap.page_allocator, o.pts.items.len) catch return error.OutOfMemory;
        var cur = Pt{
            .x = fx(hdr.start.x) * scale + shift,
            .y = fx(hdr.start.y) * scale,
        };
        o.note(cur);
        o.emit(cur);

        var p: usize = off + @sizeOf(PolyHeader);
        const end = off + cb;
        var guard: u32 = 0;
        while (p + @sizeOf(PolyCurve) <= end and guard < 256) : (guard += 1) {
            const cv: *const PolyCurve = @ptrCast(@alignCast(native.ptr + p));
            const cpfx: usize = cv.cpfx;
            const body = p + @sizeOf(PolyCurve);
            if (cpfx == 0 or body + cpfx * @sizeOf(PointFx) > end) break;

            switch (cv.w_type) {
                TT_PRIM_LINE => {
                    for (0..cpfx) |i| {
                        const pf: *const PointFx = @ptrCast(@alignCast(native.ptr + body + i * @sizeOf(PointFx)));
                        cur = .{ .x = fx(pf.x) * scale + shift, .y = fx(pf.y) * scale };
                        o.note(cur);
                        o.emit(cur);
                    }
                },
                TT_PRIM_QSPLINE => {
                    if (cpfx == 1) {
                        const pf: *const PointFx = @ptrCast(@alignCast(native.ptr + body));
                        cur = .{ .x = fx(pf.x) * scale + shift, .y = fx(pf.y) * scale };
                        o.note(cur);
                        o.emit(cur);
                    } else {
                        // 标准约定：第 j 段控制点是清单里的第 j 个点，
                        // 终点是它和下一个点的中点；最后一段的终点是最后一个点本身。
                        var j: usize = 0;
                        while (j + 1 < cpfx) : (j += 1) {
                            const a: *const PointFx = @ptrCast(@alignCast(native.ptr + body + j * @sizeOf(PointFx)));
                            const b: *const PointFx = @ptrCast(@alignCast(native.ptr + body + (j + 1) * @sizeOf(PointFx)));
                            const ctrl = Pt{ .x = fx(a.x) * scale + shift, .y = fx(a.y) * scale };
                            const nxt = Pt{ .x = fx(b.x) * scale + shift, .y = fx(b.y) * scale };
                            const stop = if (j + 2 == cpfx) nxt else Pt{
                                .x = (ctrl.x + nxt.x) * 0.5,
                                .y = (ctrl.y + nxt.y) * 0.5,
                            };
                            emitQuad(o, cur, ctrl, stop);
                            cur = stop;
                        }
                    }
                },
                TT_PRIM_CSPLINE => {
                    var k: usize = 0;
                    while (k + 2 < cpfx) : (k += 3) {
                        const p0 = pointAt(native, body + k * @sizeOf(PointFx), scale, shift);
                        const p1 = pointAt(native, body + (k + 1) * @sizeOf(PointFx), scale, shift);
                        const p2 = pointAt(native, body + (k + 2) * @sizeOf(PointFx), scale, shift);
                        emitCubic(o, cur, p0, p1, p2);
                        cur = p2;
                    }
                },
                else => break,
            }
            p = body + cpfx * @sizeOf(PointFx);
        }

        off += cb;
    }
}

fn pointAt(native: []const u8, at: usize, scale: f32, shift: f32) Pt {
    const pf: *const PointFx = @ptrCast(@alignCast(native.ptr + at));
    return .{ .x = fx(pf.x) * scale + shift, .y = fx(pf.y) * scale };
}

/// 二次贝塞尔按控制多边形长度切片（控制点也计入包围盒，曲线不出凸包）
fn emitQuad(o: *Outline, p0: Pt, c: Pt, p1: Pt) void {
    o.note(c);
    const approx = dist(p0, c) + dist(c, p1);
    const n: usize = @intCast(std.math.clamp(@as(i32, @intFromFloat(@ceil(approx / FLAT_STEP_PX))), 1, 48));
    var i: usize = 1;
    while (i <= n) : (i += 1) {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
        const mt = 1.0 - t;
        const q = Pt{
            .x = mt * mt * p0.x + 2.0 * mt * t * c.x + t * t * p1.x,
            .y = mt * mt * p0.y + 2.0 * mt * t * c.y + t * t * p1.y,
        };
        o.note(q);
        o.emit(q);
    }
}

fn emitCubic(o: *Outline, p0: Pt, c1: Pt, c2: Pt, p1: Pt) void {
    o.note(c1);
    o.note(c2);
    const approx = dist(p0, c1) + dist(c1, c2) + dist(c2, p1);
    const n: usize = @intCast(std.math.clamp(@as(i32, @intFromFloat(@ceil(approx / FLAT_STEP_PX))), 1, 48));
    var i: usize = 1;
    while (i <= n) : (i += 1) {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
        const mt = 1.0 - t;
        o.emit(.{
            .x = mt * mt * mt * p0.x + 3.0 * mt * mt * t * c1.x + 3.0 * mt * t * t * c2.x + t * t * t * p1.x,
            .y = mt * mt * mt * p0.y + 3.0 * mt * mt * t * c1.y + 3.0 * mt * t * t * c2.y + t * t * t * p1.y,
        });
    }
}

fn dist(a: Pt, b: Pt) f32 {
    const dx = a.x - b.x;
    const dy = a.y - b.y;
    return @sqrt(dx * dx + dy * dy);
}

const Crossing = struct { x: f32, dir: i8 };

/// 扫描线填充：每行 16 条子扫描线，横向按面积精确拆分。
/// `cha` = 1（灰度）或 3（ClearType 3x1）：横向网格从 1px 换成 1/3px，
/// 归一化随宽度一起变（每个子窗口的满格长度是 1/cha 而不是 1）。
fn fill(o: Outline, left: i32, top: i32, w: u32, h: u32, out: []u8, cha: u32) !void {
    const chaf: f32 = @floatFromInt(cha);
    const sw: usize = @as(usize, w) * cha;
    const swf: f32 = @floatFromInt(sw);
    const acc = try std.heap.page_allocator.alloc(f32, sw + 2);
    defer std.heap.page_allocator.free(acc);

    var xs: [512]Crossing = undefined;
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        @memset(acc, 0);
        const row_base = @as(f32, @floatFromInt(@as(i32, @intCast(y))));
        var s: usize = 0;
        while (s < SUBS) : (s += 1) {
            const ys = row_base + (@as(f32, @floatFromInt(s)) + 0.5) / @as(f32, @floatFromInt(SUBS));

            // 收集所有与这条子扫描线相交的边（局部坐标：X 向右、Y 向下）
            var nx: usize = 0;
            const pts = o.pts.items;
            for (o.starts.items, 0..) |start_idx, ci| {
                const end_idx = if (ci + 1 < o.starts.items.len) o.starts.items[ci + 1] else pts.len;
                if (end_idx - start_idx < 2) continue;
                var i = start_idx;
                while (i < end_idx) : (i += 1) {
                    const a = pts[i];
                    const b = if (i + 1 < end_idx) pts[i + 1] else pts[start_idx];
                    const ay = @as(f32, @floatFromInt(top)) - a.y;
                    const by = @as(f32, @floatFromInt(top)) - b.y;
                    if ((ay <= ys and by > ys) or (by <= ys and ay > ys)) {
                        if (nx >= xs.len) continue;
                        const t = (ys - ay) / (by - ay);
                        const x = a.x + t * (b.x - a.x) - @as(f32, @floatFromInt(left));
                        xs[nx] = .{ .x = x, .dir = if (by > ay) @as(i8, 1) else @as(i8, -1) };
                        nx += 1;
                    }
                }
            }
            if (nx < 2) continue;
            sortCrossings(xs[0..nx]);

            // 非零环绕：从左往右扫，winding != 0 的区间就是要填的
            var winding: i32 = 0;
            var span_start: f32 = 0;
            for (xs[0..nx]) |c| {
                const was_in = winding != 0;
                winding += c.dir;
                const now_in = winding != 0;
                if (!was_in and now_in) {
                    span_start = c.x;
                } else if (was_in and !now_in) {
                    addSpan(acc, span_start * chaf, c.x * chaf, swf);
                }
            }
        }

        // 归一化：addSpan 把跨度拆进"格子"，一个格子被整格覆盖就累加 1.0
        // （cha=3 时格子宽 1/3 px，但每格满值仍是 1.0），所以覆盖率 = acc / 子扫描线数。
        // 这里不能再乘 cha —— 乘了会把三通道整体提亮 3 倍并被 clamp 在 255
        // （ct_probe 的"三通道均值 == 同级灰度覆盖率"自洽检查会立刻发现）。
        const inv: f32 = 255.0 / @as(f32, @floatFromInt(SUBS));
        var k: usize = 0;
        while (k < sw) : (k += 1) {
            const v = acc[k] * inv;
            out[@as(usize, y) * sw + k] = @intFromFloat(std.math.clamp(v, 0.0, 255.0));
        }
    }
}

/// 把一段水平跨度 [xa, xb) 加到累加器：跨过像素边界的地方按小数面积拆
fn addSpan(acc: []f32, xa_in: f32, xb_in: f32, wf: f32) void {
    var xa = xa_in;
    var xb = xb_in;
    if (xb <= xa) return;
    if (xb <= 0 or xa >= wf) return;
    if (xa < 0) xa = 0;
    if (xb > wf) xb = wf;

    const px0: usize = @intFromFloat(@floor(xa));
    const px1: usize = @intFromFloat(@floor(xb));
    if (px0 == px1) {
        acc[px0] += xb - xa;
        return;
    }
    acc[px0] += @as(f32, @floatFromInt(px0 + 1)) - xa;
    var k = px0 + 1;
    while (k < px1) : (k += 1) acc[k] += 1.0;
    if (px1 < acc.len) acc[px1] += xb - @as(f32, @floatFromInt(px1));
}

fn sortCrossings(list: []Crossing) void {
    var i: usize = 1;
    while (i < list.len) : (i += 1) {
        const v = list[i];
        var j = i;
        while (j > 0 and list[j - 1].x > v.x) : (j -= 1) list[j] = list[j - 1];
        list[j] = v;
    }
}

// ---------------- 自证测试：三通道必须是"1px 三等分"，不是"提亮 3 倍" ----------------

fn rectOutline(pts: []const Pt, starts: []const usize) Outline {
    var o = Outline{};
    for (pts) |p| o.pts.append(std.heap.page_allocator, p) catch unreachable;
    for (starts) |s| o.starts.append(std.heap.page_allocator, s) catch unreachable;
    return o;
}

fn freeOutline(o: *Outline) void {
    o.pts.deinit(std.heap.page_allocator);
    o.starts.deinit(std.heap.page_allocator);
}

test "fill cha=3：左边缘按 1/3 子窗口分列，R/G/B 不同" {
    // 矩形 x∈[0.4,10.0)。注意 y 向上（fill 里用 top - y 翻过来），这里 y∈[0,4) 铺满所有行。
    const ps = [_]Pt{ .{ .x = 0.4, .y = 0 }, .{ .x = 10.0, .y = 0 }, .{ .x = 10.0, .y = 4 }, .{ .x = 0.4, .y = 4 } };
    const st = [_]usize{0};
    var o = rectOutline(&ps, &st);
    defer freeOutline(&o);

    const w: u32 = 10;
    const h: u32 = 4;
    const out = try std.heap.page_allocator.alloc(u8, @as(usize, w) * h * 3);
    defer std.heap.page_allocator.free(out);
    try fill(o, 0, 4, w, h, out, 3);

    // 左边缘列：子窗口 [0,1/3) 完全在矩形外 → R=0；[1/3,2/3) 覆盖 0.4~2/3 ≈ 80%；
    // [2/3,1) 完全在内 → B=255。这一列三通道必须不同，且 R<G<B。
    const r0 = out[0];
    const g0 = out[1];
    const b0 = out[2];
    try std.testing.expect(r0 == 0);
    try std.testing.expect(g0 >= 190 and g0 <= 215);
    try std.testing.expect(b0 == 255);

    // 中间列整列覆盖 → 三通道都满
    const ci = (@as(usize, 1) * w + 5) * 3;
    try std.testing.expectEqual(@as(u8, 255), out[ci]);
    try std.testing.expectEqual(@as(u8, 255), out[ci + 1]);
    try std.testing.expectEqual(@as(u8, 255), out[ci + 2]);
}

test "fill cha=3：三通道均值等于同级 1x 覆盖率（提亮/归一化错误会立刻炸）" {
    // 斜边三角形：横向覆盖是按列拆开的，这条不变量才有区分力（整块实心区域两者恒等）
    const ps = [_]Pt{ .{ .x = 0.0, .y = 0.0 }, .{ .x = 12.0, .y = 0.0 }, .{ .x = 0.0, .y = 9.0 } };
    const st = [_]usize{0};
    var o = rectOutline(&ps, &st);
    defer freeOutline(&o);

    const w: u32 = 12;
    const h: u32 = 9;
    const gray = try std.heap.page_allocator.alloc(u8, @as(usize, w) * h);
    defer std.heap.page_allocator.free(gray);
    const rgb = try std.heap.page_allocator.alloc(u8, @as(usize, w) * h * 3);
    defer std.heap.page_allocator.free(rgb);
    try fill(o, 0, 9, w, h, gray, 1);
    try fill(o, 0, 9, w, h, rgb, 3);

    var worst: i32 = 0;
    var i: usize = 0;
    while (i < gray.len) : (i += 1) {
        const sum: i32 = @as(i32, rgb[i * 3]) + @as(i32, rgb[i * 3 + 1]) + @as(i32, rgb[i * 3 + 2]);
        const mean: i32 = @divTrunc(sum + 1, 3); // +1 是四舍五入
        const d: i32 = @intCast(@abs(mean - @as(i32, gray[i])));
        if (d > worst) worst = d;
    }
    // 只有逐通道取整误差，允许 2/255
    try std.testing.expect(worst <= 2);
}
