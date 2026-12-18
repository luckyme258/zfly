//! 后台解码（第 3 条）：工作线程解码 → 主线程取回像素再去上传。
//!
//! 为什么要这一层：`decodeRGBA8` 是纯 CPU + `HeapAlloc`，跟 D3D11 没关系，
//! **可以随便在别的线程跑**；但 `ID3D11Device::CreateTexture2D` 不是线程安全的，
//! 必须在主线程（那条唯一持 device 的线程）做。所以切分点是"像素就绪"这一刀：
//! 线程只负责把字节变成 RGBA8，主线程 `poll()` 到结果后自己 `createTexture`。
//!
//! 实现上刻意不用 `Condition`：worker 用 1ms 睡眠轮询队列，主线程 `poll()` 只加一次锁。
//! 4000×3000 一张的解码是几十毫秒量级，1ms 的调度误差完全吃掉，换来的是没有条件变量
//! 唤醒/丢失唤醒那一套坑，代码少一半。
//!
//! 生命周期：`submit` 会**拷贝**入参字节（调用方可以立刻释放原缓冲）；
//! `poll` 拿到的结果里 `Decoded` 的像素由 stb 分配器持有，用完后必须 `deinit()`。

const std = @import("std");
const decode = @import("decode.zig");

/// 线程内睡眠。0.17 没有 std.Thread.sleep / std.time.sleep 了，
/// 剩下的 std.Io.sleep 要一个 Io 实例、还返回 Cancelable，工作线程用不起。
/// 反正 stb 的分配钩子已经绑了 kernel32，这里直接调 Win32 Sleep 最省。
extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;

/// 同时在飞的请求上限。UI 场景（头像、表情、图标）一次最多七八张，够了。
/// 0.17 里 `std.Thread.Mutex` 已经不存在了（Thread.zig 里只有 Thread 本身）。
/// 现成的两个候选都不合适：`std.atomic.Mutex` 是 enum 语义的自旋标记，
/// `std.Io.Mutex` 要一个 Io 实例。这里临界区只动几个字段（队列槽、计数），
/// 自己写一把最朴素的自旋锁：拿到就好，不需要排队、不需要分配、不需要 Io。
const Spin = struct {
    locked: std.atomic.Value(bool) = .init(false),

    fn lock(s: *Spin) void {
        while (s.locked.swap(true, .acquire)) {
            // 先自旋一小会再看一眼：临界区极短，退避反而更慢
            while (s.locked.load(.monotonic)) std.atomic.spinLoopHint();
        }
    }

    fn unlock(s: *Spin) void {
        s.locked.store(false, .release);
    }
};
pub const max_jobs = 8;

pub const Error = error{
    /// 队列满了，等主线程取走结果再来。
    QueueFull,
    /// 空输入。
    EmptyData,
    /// `deinit` 之后还提交。
    Closed,
    /// 分配拷贝缓冲失败。
    OutOfMemory,
};

/// 一次解码请求。
const Req = struct {
    id: u32,
    bytes: []u8,
    /// 解码后不超过这个宽高（等比、不放大）；0 = 原尺寸
    max_w: u32 = 0,
    max_h: u32 = 0,
};

/// 一次解码结果。`value` 是 error union：失败时调用方自己决定是重试还是丢弃。
pub const Result = struct {
    id: u32,
    value: decode.DecodeError!decode.Decoded,
};

pub const Decoder = struct {
    alloc: std.mem.Allocator,
    spin: Spin = .{},
    reqs: [max_jobs]?Req = @splat(null),
    done: [max_jobs]?Result = @splat(null),
    thread: ?std.Thread = null,
    closing: bool = false,
    next_id: u32 = 1,

    /// 在**调用方栈/堆上**初始化并拉起线程。`Decoder` 不能按值返回：
    /// worker 拿到的是它的地址，值一挪地址就废了。
    pub fn init(self: *Decoder, alloc: std.mem.Allocator) !void {
        self.* = .{ .alloc = alloc };
        self.thread = try std.Thread.spawn(.{}, workerMain, .{self});
    }

    /// 只初始化队列、不启 worker。给要求确定性的测试用：worker 在跑的时候，
    /// submit 塞得再快也可能被当场取走，"塞满" 这件事本身就是竞态。
    pub fn initIdle(self: *Decoder, alloc: std.mem.Allocator) void {
        self.* = .{ .alloc = alloc };
    }

    /// 停线程并清掉所有在飞与已完成但没人取的结果。
    pub fn deinit(self: *Decoder) void {
        self.spin.lock();
        self.closing = true;
        self.spin.unlock();

        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        for (&self.reqs) |*slot| {
            if (slot.*) |r| {
                self.alloc.free(r.bytes);
                slot.* = null;
            }
        }
        for (&self.done) |*slot| {
            if (slot.*) |*res| {
                if (res.value) |d| d.deinit() else |_| {}
                slot.* = null;
            }
        }
    }

    /// 提交一份图片字节（会被拷贝走）。返回请求 id，便于和结果对应。
    pub fn submit(self: *Decoder, bytes: []const u8) Error!u32 {
        return self.submitScaled(bytes, 0, 0);
    }

    /// 提交一份图片字节，并指定**解码后不超过 `max_w × max_h`**（等比、不放大）。
    ///
    /// 这是卡片墙的正解：1920×1080 原图在卡片里只显示 300×168，先缩再上传，
    /// 上传量降到 1/16、mip 也只在 300 宽的图上生成（`createTextureRGBA8` 的
    /// CPU 逐级 box 才是真开销）。缩放本身也在工作线程做，主线程只接结果。
    /// 传 0 或比原图大 = 不缩放。
    pub fn submitScaled(self: *Decoder, bytes: []const u8, max_w: u32, max_h: u32) Error!u32 {
        if (bytes.len == 0) return error.EmptyData;
        const copy = self.alloc.dupe(u8, bytes) catch return error.OutOfMemory;

        self.spin.lock();
        defer self.spin.unlock();
        if (self.closing) {
            self.alloc.free(copy);
            return error.Closed;
        }
        for (&self.reqs) |*slot| {
            if (slot.* == null) {
                const id = self.next_id;
                self.next_id +%= 1;
                if (self.next_id == 0) self.next_id = 1;
                slot.* = .{ .id = id, .bytes = copy, .max_w = max_w, .max_h = max_h };
                return id;
            }
        }
        self.alloc.free(copy);
        return error.QueueFull;
    }

    /// 主线程每帧调用一次。取走一个已完成结果；没有就返回 null。
    pub fn poll(self: *Decoder) ?Result {
        self.spin.lock();
        defer self.spin.unlock();
        for (&self.done) |*slot| {
            if (slot.*) |r| {
                slot.* = null;
                return r;
            }
        }
        return null;
    }

    /// 还在排队或在解的数量（给 HUD / 限流用）。
    pub fn inflight(self: *Decoder) usize {
        self.spin.lock();
        defer self.spin.unlock();
        var n: usize = 0;
        for (&self.reqs) |*slot| {
            if (slot.* != null) n += 1;
        }
        for (&self.done) |*slot| {
            if (slot.* != null) n += 1;
        }
        return n;
    }
};

fn workerMain(self: *Decoder) void {
    while (true) {
        var job: ?Req = null;
        {
            self.spin.lock();
            defer self.spin.unlock();
            if (self.closing) return;
            for (&self.reqs) |*slot| {
                if (slot.*) |r| {
                    job = r;
                    slot.* = null;
                    break;
                }
            }
        }

        const r = job orelse {
            Sleep(1); // 1ms 轮询，空转成本可以忽略
            continue;
        };

        // 解码在锁外做：stb 无共享全局状态，可以和其他线程并行。
        const val = if (r.max_w != 0 and r.max_h != 0)
            decode.decodeScaledRGBA8(r.bytes, r.max_w, r.max_h)
        else
            decode.decodeRGBA8(r.bytes);
        self.alloc.free(r.bytes);

        self.spin.lock();
        var stored = false;
        for (&self.done) |*slot| {
            if (slot.* == null) {
                slot.* = .{ .id = r.id, .value = val };
                stored = true;
                break;
            }
        }
        self.spin.unlock();

        // 结果槽也满了（主线程一直没 poll）：这帧结果丢掉，别泄漏像素。
        if (!stored) {
            if (val) |d| d.deinit() else |_| {}
        }
    }
}

// ---------------------------------------------------------------- tests

const quad_png = @embedFile("testdata/quad.png");

fn expectColor(px: []const u8, w: u32, x: u32, y: u32, rgb: [3]u8) !void {
    const i = (@as(usize, y) * w + x) * 4;
    try std.testing.expectEqual(rgb[0], px[i]);
    try std.testing.expectEqual(rgb[1], px[i + 1]);
    try std.testing.expectEqual(rgb[2], px[i + 2]);
}

test "async: 工作线程解 PNG，主线程取回且颜色正确" {
    var dec: Decoder = undefined;
    try dec.init(std.testing.allocator);
    defer dec.deinit();

    const id = try dec.submit(quad_png);
    try std.testing.expectEqual(@as(usize, 1), dec.inflight());

    var got: ?Result = null;
    var spins: usize = 0;
    while (spins < 500) : (spins += 1) {
        if (dec.poll()) |r| {
            got = r;
            break;
        }
        Sleep(1);
    }
    const r = got orelse return error.Timeout;
    try std.testing.expectEqual(id, r.id);
    const d = try r.value;
    defer d.deinit();
    try std.testing.expectEqual(@as(u32, 8), d.width);
    try std.testing.expectEqual(@as(u32, 8), d.height);
    try expectColor(d.pixels, d.width, 1, 1, .{ 230, 60, 60 });
    try expectColor(d.pixels, d.width, 6, 6, .{ 40, 200, 230 });
}

test "async: submitScaled 在工作线程里缩到显示尺寸" {
    var dec: Decoder = undefined;
    try dec.init(std.testing.allocator);
    defer dec.deinit();

    _ = try dec.submitScaled(quad_png, 4, 4);
    var got: ?Result = null;
    var spins: usize = 0;
    while (spins < 500) : (spins += 1) {
        if (dec.poll()) |r| {
            got = r;
            break;
        }
        Sleep(1);
    }
    const r = got orelse return error.Timeout;
    const d = try r.value;
    defer d.deinit();
    try std.testing.expectEqual(@as(u32, 4), d.width);
    try std.testing.expectEqual(@as(u32, 4), d.height);
    try std.testing.expect(d.scaled);
    try expectColor(d.pixels, d.width, 0, 0, .{ 230, 60, 60 });
    try expectColor(d.pixels, d.width, 3, 3, .{ 40, 200, 230 });
}

test "async: 坏数据通过结果回来，不崩线程" {
    var dec: Decoder = undefined;
    try dec.init(std.testing.allocator);
    defer dec.deinit();

    _ = try dec.submit("not an image");
    var got: ?Result = null;
    var spins: usize = 0;
    while (spins < 500) : (spins += 1) {
        if (dec.poll()) |r| {
            got = r;
            break;
        }
        Sleep(1);
    }
    const r = got orelse return error.Timeout;
    try std.testing.expectError(error.DecodeFailed, r.value);
}

test "async: 队列满与关闭态都是错误返回，不静默丢" {
    var dec: Decoder = undefined;
    dec.initIdle(std.testing.allocator);
    defer dec.deinit();

    // 不起 worker：队列满不满完全由这里控制。之前这条测试是塞 max_jobs+2 个必然
    // 解码失败的数据，指望其中一次撞上 QueueFull —— 但 worker 取到就立刻再取，
    // 只在队列空时才睡 1ms，塞得再快也可能被当场清空，"塞满"本身就是竞态。
    var i: usize = 0;
    while (i < max_jobs) : (i += 1) _ = try dec.submit("x");
    try std.testing.expectError(error.QueueFull, dec.submit("x"));
    try std.testing.expectError(error.EmptyData, dec.submit(&.{}));

    // 关掉之后必须明确报 Closed，不能静默把请求收下。
    // deinit 可重入：这里先关一次，defer 再跑一次是安全的（槽位已清空、线程已 null）。
    dec.deinit();
    try std.testing.expectError(error.Closed, dec.submit("x"));
}
