//! 补间（tween）——框架最小动画层。
//!
//! 只做"数值随时间怎么变"这一件事，不碰场景、不碰 D3D：
//! 调用方每帧把 `now_ms` 递进来，得到插值后的值；要不要再出一帧由调用方决定。
//! 时间轴由外面给（App 用 `GetTickCount64`），这样单测能把时间随意拨。
//!
//! 为什么不做"动画对象挂到节点上"：节点每帧重建，状态挂在节点上等于每帧丢一次；
//! 动画状态必须在视图之外的宿主里（App / 消费方自己的结构）。
//!
//! 规格照 MyGo 的 `AnimationFrame` 的语义搬：**插值是纯函数、进度按毫秒、
//! 走完就不再变**（不循环、不回弹），循环留给调用方自己重开。

const std = @import("std");

pub const Ease = enum {
    linear,
    /// t^3 的补：起步快、收尾慢（UI 里最常用的"快速到位"）
    out_cubic,
    /// 两头慢中间快（位移类）
    in_out_cubic,

    pub fn apply(self: Ease, t: f32) f32 {
        const x = std.math.clamp(t, 0, 1);
        return switch (self) {
            .linear => x,
            .out_cubic => blk: {
                const inv = 1 - x;
                break :blk 1 - inv * inv * inv;
            },
            .in_out_cubic => if (x < 0.5)
                4 * x * x * x
            else
                1 - std.math.pow(f32, -2 * x + 2, 3) / 2,
        };
    }
};

pub const Tween = struct {
    from: f32 = 0,
    to: f32 = 1,
    /// 起点时间（毫秒，单调钟）
    start_ms: u64 = 0,
    /// 时长；0 = 立刻到终点（不产生中间帧）
    dur_ms: u64 = 0,
    ease: Ease = .out_cubic,

    /// 当前进度 0..1
    pub fn t(self: Tween, now_ms: u64) f32 {
        if (self.dur_ms == 0) return 1;
        if (now_ms <= self.start_ms) return 0;
        const dt = now_ms - self.start_ms;
        if (dt >= self.dur_ms) return 1;
        return @as(f32, @floatFromInt(dt)) / @as(f32, @floatFromInt(self.dur_ms));
    }

    /// 当前值（已过缓动）
    pub fn value(self: Tween, now_ms: u64) f32 {
        return self.from + (self.to - self.from) * self.ease.apply(self.t(now_ms));
    }

    pub fn finished(self: Tween, now_ms: u64) bool {
        return self.t(now_ms) >= 1;
    }

    /// 从 `now` 起重开一段：起点取当前值（这样打断也不会跳）
    pub fn restart(self: *Tween, now_ms: u64, to: f32, dur_ms: u64) void {
        self.from = self.value(now_ms);
        self.to = to;
        self.start_ms = now_ms;
        self.dur_ms = dur_ms;
    }
};

/// 一条轨：值 + 补间 + "上一帧还活着吗"，给调用方省一个 bool
pub const Track = struct {
    tw: Tween = .{},
    /// 上一帧是否还在跑（用来判断"这一帧要不要再要一帧"）
    running: bool = false,

    pub fn value(self: Track, now_ms: u64) f32 {
        return self.tw.value(now_ms);
    }

    /// 每帧调一次：返回 true = 还在跑，调用方应该继续要帧
    pub fn step(self: *Track, now_ms: u64) bool {
        self.running = !self.tw.finished(now_ms);
        return self.running;
    }

    pub fn start(self: *Track, now_ms: u64, from: f32, to: f32, dur_ms: u64) void {
        self.tw.from = from;
        self.tw.to = to;
        self.tw.start_ms = now_ms;
        self.tw.dur_ms = dur_ms;
        self.running = dur_ms > 0;
    }
};

pub fn lerp(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * std.math.clamp(t, 0, 1);
}

test "ease：端点固定、单调" {
    for ([_]Ease{ .linear, .out_cubic, .in_out_cubic }) |e| {
        try std.testing.expectEqual(@as(f32, 0), e.apply(0));
        try std.testing.expectEqual(@as(f32, 1), e.apply(1));
        var prev: f32 = 0;
        var i: u8 = 1;
        while (i <= 20) : (i += 1) {
            const v = e.apply(@as(f32, @floatFromInt(i)) / 20);
            try std.testing.expect(v >= prev);
            prev = v;
        }
    }
}

test "tween：时间没到起点是 0，走完是终点" {
    const tw = Tween{ .from = 10, .to = 20, .start_ms = 100, .dur_ms = 200, .ease = .linear };
    try std.testing.expectEqual(@as(f32, 0), tw.t(50));
    try std.testing.expectEqual(@as(f32, 10), tw.value(50));
    try std.testing.expectEqual(@as(f32, 15), tw.value(200));
    try std.testing.expectEqual(@as(f32, 20), tw.value(400));
    try std.testing.expect(tw.finished(300));
    try std.testing.expect(!tw.finished(299));
}

test "tween：dur=0 立刻到终点" {
    const tw = Tween{ .from = 1, .to = 9, .start_ms = 5, .dur_ms = 0 };
    try std.testing.expectEqual(@as(f32, 9), tw.value(0));
    try std.testing.expect(tw.finished(0));
}

test "tween.restart：从当前值起跑，不跳" {
    var tw = Tween{ .from = 0, .to = 100, .start_ms = 0, .dur_ms = 1000, .ease = .linear };
    const mid = tw.value(500); // 50
    try std.testing.expectEqual(@as(f32, 50), mid);
    tw.restart(500, 0, 200);
    try std.testing.expectEqual(@as(f32, 50), tw.from);
    try std.testing.expectEqual(@as(f32, 25), tw.value(600));
}

test "track.step：跑完那一帧返回 false" {
    var tr = Track{};
    tr.start(1000, 0, 1, 100);
    try std.testing.expect(tr.step(1050));
    try std.testing.expect(!tr.step(1100));
    try std.testing.expectEqual(@as(f32, 1), tr.value(2000));
}

test "lerp 夹住 t" {
    try std.testing.expectEqual(@as(f32, 5), lerp(5, 9, -1));
    try std.testing.expectEqual(@as(f32, 9), lerp(5, 9, 2));
    try std.testing.expectEqual(@as(f32, 7), lerp(5, 9, 0.5));
}
