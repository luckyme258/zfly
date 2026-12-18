//! 脏区集合：一次更新里可能有好几处互不相干的变化（一个按钮 hover + 右边一段文字），
//! 用一个包围盒会把中间大片没变的像素一起重画；多块才是真省。
//!
//! 独立模块而不是塞进 backend：scene 负责"哪里变了"、backend 负责"怎么重画"，
//! 两边共用同一个集合类型，谁也就不用反向依赖谁。

const std = @import("std");

pub const max_rects = 8;
/// 两块之间空白小于这个像素数就合并：多扫一遍顶点 / 多一次 Draw 的代价，
/// 比多拷那点像素贵（尤其是 UMA 上）
const merge_gap: i32 = 24;

pub const Rect = struct {
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,

    pub fn w(self: Rect) i32 {
        return @max(0, self.x1 - self.x0);
    }
    pub fn h(self: Rect) i32 {
        return @max(0, self.y1 - self.y0);
    }
    pub fn area(self: Rect) i64 {
        return @as(i64, self.w()) * @as(i64, self.h());
    }
    pub fn mergeWith(self: Rect, o: Rect) Rect {
        return .{
            .x0 = @min(self.x0, o.x0),
            .y0 = @min(self.y0, o.y0),
            .x1 = @max(self.x1, o.x1),
            .y1 = @max(self.y1, o.y1),
        };
    }
    /// 两块挨得太近（间隔小于 merge_gap）就算"同一处变化"
    fn near(self: Rect, o: Rect) bool {
        return !(o.x1 + merge_gap <= self.x0 or o.x0 - merge_gap >= self.x1 or
            o.y1 + merge_gap <= self.y0 or o.y0 - merge_gap >= self.y1);
    }
};

pub const Set = struct {
    rects: [max_rects]Rect = undefined,
    count: usize = 0,
    full: bool = true,

    pub fn reset(self: *Set) void {
        self.count = 0;
        self.full = false;
    }

    pub fn addFull(self: *Set) void {
        self.full = true;
        self.count = 0;
    }

    pub fn add(self: *Set, x: f32, y: f32, w: f32, h: f32) void {
        if (self.full) return;
        const box: Rect = .{
            .x0 = @intFromFloat(@floor(x)),
            .y0 = @intFromFloat(@floor(y)),
            .x1 = @intFromFloat(@ceil(x + w)),
            .y1 = @intFromFloat(@ceil(y + h)),
        };
        if (box.x1 <= box.x0 or box.y1 <= box.y0) return;

        if (self.count < max_rects) {
            self.rects[self.count] = box;
            self.count += 1;
        } else {
            // 满了：把"合并后浪费面积最小"的那一对并掉，而不是退回整屏 —— 否则一处高频小变化
            // 只要凑够 9 块就把整帧拖成全屏
            var bi: usize = 0;
            var bj: usize = 1;
            var best: i64 = std.math.maxInt(i64);
            var i: usize = 0;
            while (i < self.count) : (i += 1) {
                var j: usize = i + 1;
                while (j <= self.count) : (j += 1) {
                    const o: Rect = if (j == self.count) box else self.rects[j];
                    const waste = self.rects[i].mergeWith(o).area() - self.rects[i].area() - o.area();
                    if (waste < best) {
                        best = waste;
                        bi = i;
                        bj = j;
                    }
                }
            }
            if (bj == self.count) {
                self.rects[bi] = self.rects[bi].mergeWith(box);
            } else {
                self.rects[bi] = self.rects[bi].mergeWith(self.rects[bj]);
                self.rects[bj] = self.rects[self.count - 1];
                self.count -= 1;
            }
        }
        self.coalesce();
    }

    /// 反复把挨得太近的并起来，直到没有可并的
    fn coalesce(self: *Set) void {
        while (true) {
            var merged = false;
            var i: usize = 0;
            while (i < self.count and !merged) : (i += 1) {
                var j: usize = i + 1;
                while (j < self.count) : (j += 1) {
                    if (self.rects[i].near(self.rects[j])) {
                        self.rects[i] = self.rects[i].mergeWith(self.rects[j]);
                        self.rects[j] = self.rects[self.count - 1];
                        self.count -= 1;
                        merged = true;
                        break;
                    }
                }
            }
            if (!merged) break;
        }
    }

    pub fn isEmpty(self: *const Set) bool {
        if (self.full) return false;
        return self.count == 0;
    }

    /// 所有脏区的总像素（HUD 上用这个比"包围盒面积"诚实）
    pub fn pixelCount(self: *const Set) i64 {
        var n: i64 = 0;
        for (self.rects[0..self.count]) |r| n += r.area();
        return n;
    }

    /// 包围盒（只用于日志/显示）
    pub fn bounds(self: *const Set) Rect {
        if (self.count == 0) return .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
        var r = self.rects[0];
        for (self.rects[1..self.count]) |o| r = r.mergeWith(o);
        return r;
    }
};
