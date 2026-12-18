//! 跨帧 Diff：比较两帧的快照序列，算出"哪些像素需要重画"。
//!
//! 单独成文件而不是留在 scene.zig：它是纯逻辑（只依赖 layout 的矩形和 dirty 的集合），
//! 可以脱离 D3D11 / DirectWrite 在 `zig build test` 里裸跑。
//!
//! 配对分两级：
//!
//! 1. 带 `key` 的节点**按 key 配对** —— 身份稳定，兄弟中间插入/删除都不影响别人。
//! 2. 不带 key 的节点退回**按顺序（兄弟位置）配对** —— 老行为：任何增删都会让后续
//!    整链错位，脏区一次放大到整屏（坑 61）。给"会出现/消失"的节点打上 key，
//!    就能一处一处把那块脏区收回来，不用一次改完整个场景。
//!
//! key 号段约定（app.zig 里有一份同样的注释，两边必须一致）：
//! `1–99` 输入框 / 组合串，`200–299` 菜单与浮层，`1000+` 列表行。
//! 只给"这帧可能有、下帧可能没有"的节点打，静态节点一律留 null——
//! 打多了不但没有收益，还会让 diff 多做一次 O(n) 的查找。
const std = @import("std");
const layout = @import("../layout/layout.zig");
const dirty_mod = @import("../dirty.zig");

pub const Kind = enum { box, image, text, spacer };

/// 探针开关：`ZFLY_DIFF_WHY=1` 时（app.zig 读环境后置位）每处差异打一行"哪一项变了"。
/// 放在这里而不是自己读环境：本文件要能在 `zig build test` 里裸跑，不碰 win32。
pub var debug_why: bool = false;

/// 差异归因位：位的位置就是判据顺序，跟 sameSnap 一一对应。
fn whyBits(p: Snap, q: Snap) u32 {
    var b: u32 = 0;
    if (p.kind != q.kind) b |= 1 << 0;
    if (p.radius != q.radius) b |= 1 << 1;
    if (p.border_w != q.border_w) b |= 1 << 2;
    if (p.text_hash != q.text_hash) b |= 1 << 3;
    if (p.text_size != q.text_size) b |= 1 << 4;
    if (p.hit_id != q.hit_id) b |= 1 << 5;
    if (p.tex != q.tex) b |= 1 << 6;
    if (!eqRect(p.rect, q.rect)) b |= 1 << 7;
    if (!eqColor(p.color, q.color)) b |= 1 << 8;
    if (!eqOptColor(p.color2, q.color2)) b |= 1 << 9;
    if (!eqColor(p.border_col, q.border_col)) b |= 1 << 10;
    if (!eqUv(p.uv, q.uv)) b |= 1 << 11;
    if (!eqClip(p.clip, q.clip)) b |= 1 << 12;
    return b;
}

const why_names = [_][]const u8{
    "kind", "radius", "border_w", "text",   "text_size",  "hit_id",
    "tex",  "rect",   "color",    "color2", "border_col", "uv",
    "clip",
};

/// 一帧里某个节点的可比较状态（不含指针，纯值）
pub const Snap = struct {
    rect: layout.Rect,
    kind: Kind,
    color: [4]f32,
    color2: ?[4]f32 = null,
    radius: f32 = 0,
    border_w: f32 = 0,
    border_col: [4]f32 = .{ 0, 0, 0, 0 },
    uv: [4]f32 = .{ 0, 0, 0, 0 },
    /// 外部纹理槽位（0 = 不用外部纹理）；纹理换槽也算一次视觉变化
    tex: u16 = 0,
    text_hash: u64 = 0,
    text_size: f32 = 0,
    hit_id: ?u32 = null,
    /// 裁剪矩形（滚动视口）；命中测试要用它把溢出部分排掉
    clip: ?[4]f32 = null,
    /// 跨帧身份：非 null 时按 key 配对，不随兄弟增删错位
    key: ?u32 = null,
};

pub const Diff = struct {
    changed: u32 = 0,
    /// 配对不上的图元数：只数「新增」和「删除」两侧。骨架整体换掉时它们占多数；
    /// 而滚动、移动只是位置变、配对全成功，所以这个数和 changed 不是一回事。
    added: u32 = 0,
    removed: u32 = 0,
    full: bool = false,
    /// 变了哪些块（多块，不是包围盒）
    dirty: dirty_mod.Set = .{},
};

pub fn diff(prev: []const Snap, next: []const Snap) Diff {
    var d = Diff{};
    d.dirty.reset();

    // 第一级：带 key 的两趟。key 唯一，所以不需要"已配对"标记：
    // 正向扫 next 找 prev 里的同 key（找不到=新增），反向扫 prev 找 next 里的同 key（找不到=删除）。
    for (next) |q| {
        const k = q.key orelse continue;
        if (findKey(prev, k)) |p| addPair(&d, p, q) else addAdded(&d, q);
    }
    for (prev) |p| {
        const k = p.key orelse continue;
        if (findKey(next, k) == null) addRemoved(&d, p);
    }

    // 第二级：不带 key 的子序列按顺序配对（跳过所有带 key 的）。
    // 这样"插一个带 key 的节点"不会再把后面的无 key 兄弟顶歪。
    var pi: usize = 0;
    var ni: usize = 0;
    while (true) {
        while (pi < prev.len and prev[pi].key != null) pi += 1;
        while (ni < next.len and next[ni].key != null) ni += 1;
        if (pi >= prev.len or ni >= next.len) break;
        addPair(&d, prev[pi], next[ni]);
        pi += 1;
        ni += 1;
    }
    while (pi < prev.len) : (pi += 1) {
        if (prev[pi].key == null) addRemoved(&d, prev[pi]);
    }
    while (ni < next.len) : (ni += 1) {
        if (next[ni].key == null) addAdded(&d, next[ni]);
    }

    // 骨架切换判据：配对不上的图元（新增 + 删除）占两侧较大者的一半以上，
    // 说明换掉的不是同一棵树里的内容，而是整页另一套骨架。这时 partial 只刷
    // 脏区，会把上一页的像素留在没被覆盖的地方（详情页刚暴露过这条），必须整屏重绘。
    // 用「配对失败数」而不是「变化数」当判据：滚动时改动很大但配对全部成功，
    // 那种情况绝不能判 full，否则滚动性能直接回退。
    const total: u32 = @intCast(@max(prev.len, next.len));
    if (total > 0 and (d.added + d.removed) * 2 >= total) d.full = true;

    return d;
}

fn findKey(list: []const Snap, k: u32) ?Snap {
    for (list) |x| {
        const xk = x.key orelse continue;
        if (xk == k) return x;
    }
    return null;
}

fn addPair(d: *Diff, p: Snap, q: Snap) void {
    if (sameSnap(p, q)) return;
    if (debug_why) {
        const bits = whyBits(p, q);
        var buf: [160]u8 = undefined;
        var n: usize = 0;
        var i: usize = 0;
        while (i < why_names.len) : (i += 1) {
            if (bits & (@as(u32, 1) << @intCast(i)) == 0) continue;
            const s = why_names[i];
            if (n + s.len + 1 >= buf.len) break;
            if (n > 0) {
                buf[n] = ',';
                n += 1;
            }
            @memcpy(buf[n..][0..s.len], s);
            n += s.len;
        }
        std.debug.print("[why] {s} k={?d} ({d:.1},{d:.1} {d:.0}x{d:.0})→({d:.1},{d:.1} {d:.0}x{d:.0}) clipTop={d:.1} why={s}\n", .{
            @tagName(q.kind),               q.key,
            p.rect.x,                       p.rect.y,
            p.rect.w,                       p.rect.h,
            q.rect.x,                       q.rect.y,
            q.rect.w,                       q.rect.h,
            if (q.clip) |c| c[1] else -1.0, buf[0..n],
        });
    }
    d.changed += 1;
    // 新旧两个矩形都算脏：移动/变色的节点，旧位置也得重画
    addRect(d, q.rect, q.clip);
    addRect(d, p.rect, p.clip);
}

fn addAdded(d: *Diff, s: Snap) void {
    d.added += 1;
    addOne(d, s);
}

fn addRemoved(d: *Diff, s: Snap) void {
    d.removed += 1;
    addOne(d, s);
}

fn addOne(d: *Diff, s: Snap) void {
    d.changed += 1;
    addRect(d, s.rect, s.clip);
}

fn addRect(d: *Diff, r: layout.Rect, clip: ?[4]f32) void {
    // 先按自己的裁剪矩形收窄再并进脏区：滚动列表时 18 行全都平移，
    // 不收窄的话旧矩形和新矩形一并就是"整屏高"，脏区直接失去意义
    const c = clampRect(r, clip);
    d.dirty.add(c.x, c.y, c.w, c.h);
}

fn sameSnap(p: Snap, q: Snap) bool {
    return p.kind == q.kind and
        p.radius == q.radius and
        p.border_w == q.border_w and
        p.text_hash == q.text_hash and
        p.text_size == q.text_size and
        p.hit_id == q.hit_id and
        p.tex == q.tex and
        eqRect(p.rect, q.rect) and
        eqColor(p.color, q.color) and
        eqOptColor(p.color2, q.color2) and
        eqColor(p.border_col, q.border_col) and
        eqUv(p.uv, q.uv) and
        eqClip(p.clip, q.clip);
}

/// 把矩形限制到裁剪区内；不相交就返回零矩形（unionRect 会忽略）
fn clampRect(r: layout.Rect, clip: ?[4]f32) layout.Rect {
    const c = clip orelse return r;
    const x0 = @max(r.x, c[0]);
    const y0 = @max(r.y, c[1]);
    const x1 = @min(r.x + r.w, c[2]);
    const y1 = @min(r.y + r.h, c[3]);
    if (x1 <= x0 or y1 <= y0) return .{ .x = x0, .y = y0, .w = 0, .h = 0 };
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

fn eqRect(a: layout.Rect, b: layout.Rect) bool {
    return a.x == b.x and a.y == b.y and a.w == b.w and a.h == b.h;
}

fn eqColor(a: [4]f32, b: [4]f32) bool {
    return a[0] == b[0] and a[1] == b[1] and a[2] == b[2] and a[3] == b[3];
}

fn eqOptColor(a: ?[4]f32, b: ?[4]f32) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return eqColor(a.?, b.?);
}

fn eqUv(a: [4]f32, b: [4]f32) bool {
    return a[0] == b[0] and a[1] == b[1] and a[2] == b[2] and a[3] == b[3];
}

fn eqClip(a: ?[4]f32, b: ?[4]f32) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return eqUv(a.?, b.?);
}

// ---- 测试：纯数值，不建窗口、不碰 D3D ----

fn mk(y: f32, key: ?u32) Snap {
    return .{
        .rect = .{ .x = 100, .y = y, .w = 200, .h = 10 },
        .kind = .box,
        .color = .{ 0.2, 0.2, 0.2, 1 },
        .key = key,
    };
}

fn mkColored(y: f32, key: ?u32, c: [4]f32) Snap {
    var s = mk(y, key);
    s.color = c;
    return s;
}

test "diff：完全相同的两帧不出脏区" {
    const a = [_]Snap{ mk(0, null), mk(40, null), mk(80, null) };
    const b = [_]Snap{ mk(0, null), mk(40, null), mk(80, null) };
    const d = diff(&a, &b);
    try std.testing.expectEqual(@as(u32, 0), d.changed);
    try std.testing.expect(d.dirty.isEmpty());
}

test "diff：中间插一个带 key 的节点，只脏它自己，兄弟不错位" {
    const prev = [_]Snap{ mk(0, null), mk(40, null), mk(80, null) };
    const next = [_]Snap{ mk(0, null), mk(200, 7), mk(40, null), mk(80, null) };
    const d = diff(&prev, &next);
    try std.testing.expectEqual(@as(u32, 1), d.changed);
    try std.testing.expectEqual(@as(usize, 1), d.dirty.count);
    try std.testing.expectEqual(@as(i32, 100), d.dirty.rects[0].x0);
    try std.testing.expectEqual(@as(i32, 200), d.dirty.rects[0].y0);
    try std.testing.expectEqual(@as(i32, 210), d.dirty.rects[0].y1);
}

test "diff：对照——不带 key 的插入仍然整链错位（坑 61 的老行为）" {
    const prev = [_]Snap{ mk(0, null), mk(40, null), mk(80, null) };
    const next = [_]Snap{ mk(0, null), mk(200, null), mk(40, null), mk(80, null) };
    const d = diff(&prev, &next);
    // 位置配对：0→0 不变，200↔40 变，40↔80 变，尾部 80 算新增 = 3 处
    try std.testing.expectEqual(@as(u32, 3), d.changed);
}

test "diff：带 key 的节点换颜色，只脏它自己" {
    const prev = [_]Snap{ mk(0, null), mkColored(200, 7, .{ 1, 0, 0, 1 }), mk(40, null) };
    const next = [_]Snap{ mk(0, null), mkColored(200, 7, .{ 0, 0, 1, 1 }), mk(40, null) };
    const d = diff(&prev, &next);
    try std.testing.expectEqual(@as(u32, 1), d.changed);
    try std.testing.expectEqual(@as(usize, 1), d.dirty.count);
    try std.testing.expectEqual(@as(i32, 200), d.dirty.rects[0].y0);
}

test "diff：带 key 的节点被删掉，只脏旧矩形" {
    const prev = [_]Snap{ mk(0, null), mk(200, 7), mk(40, null) };
    const next = [_]Snap{ mk(0, null), mk(40, null) };
    const d = diff(&prev, &next);
    try std.testing.expectEqual(@as(u32, 1), d.changed);
    try std.testing.expectEqual(@as(usize, 1), d.dirty.count);
    try std.testing.expectEqual(@as(i32, 200), d.dirty.rects[0].y0);
}

test "diff：带 key 的节点挪了位置，新旧两块都脏" {
    const prev = [_]Snap{mk(200, 7)};
    const next = [_]Snap{mk(400, 7)};
    const d = diff(&prev, &next);
    try std.testing.expectEqual(@as(u32, 1), d.changed);
    // 两块相距 190 > merge_gap(24)，不该被合并成一块
    try std.testing.expectEqual(@as(usize, 2), d.dirty.count);
}

test "diff：骨架整体替换（节点骤减过半）判 full" {
    // 墙 10 个图元 → 详情页 3 个：配对不上的 7 个，占 10 的 7 成 → 必须整屏重绘
    var prev: [10]Snap = undefined;
    for (&prev, 0..) |*s, i| s.* = mk(@as(f32, @floatFromInt(i)) * 40, null);
    const next = [_]Snap{ mk(0, null), mk(60, null), mk(120, null) };
    const d = diff(&prev, &next);
    try std.testing.expect(d.full);
    try std.testing.expectEqual(@as(u32, 7), d.removed);
    try std.testing.expectEqual(@as(u32, 0), d.added);
}

test "diff：只删一个节点不判 full（不能被误判成换页）" {
    const prev = [_]Snap{ mk(0, null), mk(40, null), mk(80, null), mk(120, null) };
    const next = [_]Snap{ mk(0, null), mk(40, null), mk(80, null) };
    const d = diff(&prev, &next);
    try std.testing.expect(!d.full);
    try std.testing.expectEqual(@as(u32, 1), d.removed);
}

test "diff：整屏滚动（全员位移，配对全成功）不判 full" {
    var prev: [6]Snap = undefined;
    var next: [6]Snap = undefined;
    for (0..6) |i| {
        prev[i] = mk(@as(f32, @floatFromInt(i)) * 40, null);
        next[i] = mk(@as(f32, @floatFromInt(i)) * 40 - 60, null);
    }
    const d = diff(&prev, &next);
    try std.testing.expect(!d.full);
    try std.testing.expectEqual(@as(u32, 0), d.added);
    try std.testing.expectEqual(@as(u32, 0), d.removed);
    try std.testing.expect(d.changed > 0);
}
