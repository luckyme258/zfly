//! 后台 HTTP 工作线程：UI 线程只**投递任务**和**取结果**，永不在主线程同步等网络。
//!
//! 为什么要它：`net.Session` 是同步 WinHTTP 调用，一次跨洋请求 300ms～数秒；
//! 主线程一旦直接调，窗口就冻成一张图（拖动、点击全丢）。这里的约定是：
//!   - 每个 Worker 自带**一条**工作线程 + 一个 WinHTTP Session，Session 只在自己线程里用，
//!     不跨线程共享句柄（WinHTTP 句柄跨线程用属于未定义行为范畴，别赌）；
//!   - 任务里的 url / headers / body 由 Worker **自己拷一份**，调用方投完就能释放；
//!   - 结果排队等 UI 线程 `take()`，body 归调用方，用完 `Result.deinit` 还给同一个 allocator；
//!   - 收结果有两条路，用哪条取决于界面怎么接的：
//!     · 有帧回调（`ViewHook.FrameHook`）→ 每帧 `take()` 一次，**什么也不用配**；
//!     · 没有帧回调、或界面只在"有事发生"时才推进 → 把窗口句柄交给 `wake_hwnd`，
//!       每条结果落袋后 Worker 会主动投一条 `wake_msg`，窗口过程走 `hookEvent(.wake)` 重画一帧。
//!       少了这一步，消息循环没有新消息就不出帧，`take()` 永远不会被调到，界面会卡在 loading。
//!
//! 同步原语用 SRWLOCK 做**短临界区**保护两个队列，工作线程没事干时每 5ms 轮询一次
//! （`Sleep(5)`），不用条件变量：0.17 里 `std.Io.Condition` 要串 `Io` 句柄、等待还可取消，
//! 对"一条后台线程 + 低频任务"是多余复杂度；轮询在空闲时几乎不耗 CPU，也不会出现丢唤醒。
//!
//! 上限：请求头最多 8 条（`max_headers`），够登录与常规 API 用；要更多就改这个常量。

const std = @import("std");
const net = @import("net.zig");
const win32 = @import("win32/window.zig");
const windows = std.os.windows;

pub const max_headers: usize = 8;

/// 结果落袋后投给 UI 的消息号。与 `app.zig` 的 `WM_APP_WAKE` 同一个真源
/// （`win32/window.zig` 的 `WM_WAKE` = `WM_APP + 1`），窗口过程收到就走 `hookEvent(.wake)`。
pub const wake_msg: u32 = win32.WM_WAKE;

/// 空闲时工作线程的轮询间隔
const idle_poll_ms: u32 = 5;

extern "kernel32" fn AcquireSRWLockExclusive(lock: *windows.SRWLOCK) callconv(.winapi) void;
extern "kernel32" fn ReleaseSRWLockExclusive(lock: *windows.SRWLOCK) callconv(.winapi) void;
extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;

pub const Error = error{
    TooManyHeaders,
    OutOfMemory,
};

pub const Request = struct {
    method: net.Method = .get,
    url: []const u8,
    headers: []const []const u8 = &.{},
    body: ?[]const u8 = null,
    max_bytes: usize = 32 << 20,
    timeout_ms: u32 = 30_000,
    /// 调用方自己的标记，结果原样带回（一次投多条时用来对号）
    tag: u32 = 0,
};

pub const Result = struct {
    /// `submit` 返回的编号
    id: u32,
    tag: u32,
    /// 只有真的拿到响应才有意义；`err != null` 时是 0
    status: u16 = 0,
    /// 响应体，归调用方（`deinit` 释放）
    body: []u8 = &.{},
    truncated: bool = false,
    /// 响应头里的额度三元组与"还有下一页"（都从 `net.Response` 抄过来，零分配）
    rate_limit: i64 = 0,
    rate_remaining: i64 = 0,
    rate_reset: i64 = 0,
    has_next_page: bool = false,
    /// 传输层错误（DNS / 超时 / 证书 / BadUrl…）
    err: ?anyerror = null,

    pub fn ok(self: Result) bool {
        return self.err == null and self.status >= 200 and self.status < 300;
    }

    pub fn deinit(self: *Result, alloc: std.mem.Allocator) void {
        if (self.body.len > 0) alloc.free(self.body);
        self.body = &.{};
    }
};

/// 投递之后归 Worker 所有的任务（字符串都已拷贝）
const Job = struct {
    id: u32 = 0,
    tag: u32 = 0,
    method: net.Method = .get,
    url: []u8,
    hdrs: [max_headers][]u8 = undefined,
    hn: usize = 0,
    body: ?[]u8 = null,
    max_bytes: usize = 32 << 20,
    timeout_ms: u32 = 30_000,

    fn deinit(self: *Job, alloc: std.mem.Allocator) void {
        alloc.free(self.url);
        for (self.hdrs[0..self.hn]) |h| alloc.free(h);
        self.hn = 0;
        if (self.body) |b| alloc.free(b);
        self.body = null;
    }
};

pub const Worker = struct {
    alloc: std.mem.Allocator,
    srw: windows.SRWLOCK = .{},
    jobs: std.ArrayList(Job) = .empty,
    done: std.ArrayList(Result) = .empty,
    next_id: u32 = 1,
    stop: bool = false,
    thread: ?std.Thread = null,
    /// UI 窗口句柄（用 `ViewApi.wakeHwnd()` 拿）。**0 = 不唤醒**，就是加这个字段之前的老行为。
    /// 非 0 时，每条结果落袋后 Worker 在**出锁之后**投一条 `wake_msg`，界面靠这一条重画一帧
    /// 才轮得到 `take()`。只由 UI 线程写（一般第一帧写一次），工作线程在持锁区内读，不另加锁。
    wake_hwnd: usize = 0,

    pub fn init(alloc: std.mem.Allocator) Worker {
        return .{ .alloc = alloc };
    }

    /// 起线程。失败了还能继续当"没有网络的客户端"用，所以返回错误而不是断言。
    pub fn start(self: *Worker) !void {
        self.stop = false;
        self.thread = try std.Thread.spawn(.{ .allocator = self.alloc }, loop, .{self});
    }

    /// 投递一条请求。url / headers / body 会被拷贝，投完调用方即可释放。
    pub fn submit(self: *Worker, req: Request) Error!u32 {
        if (req.headers.len > max_headers) return error.TooManyHeaders;

        var job: Job = .{ .url = try self.alloc.dupe(u8, req.url) };
        errdefer self.alloc.free(job.url);

        job.tag = req.tag;
        job.method = req.method;
        job.max_bytes = req.max_bytes;
        job.timeout_ms = req.timeout_ms;

        for (req.headers) |h| {
            job.hdrs[job.hn] = try self.alloc.dupe(u8, h);
            job.hn += 1;
        }
        errdefer for (job.hdrs[0..job.hn]) |h| self.alloc.free(h);

        if (req.body) |b| job.body = try self.alloc.dupe(u8, b);

        AcquireSRWLockExclusive(&self.srw);
        job.id = self.next_id;
        self.next_id +%= 1;
        const id = job.id;
        self.jobs.append(self.alloc, job) catch |e| {
            ReleaseSRWLockExclusive(&self.srw);
            return e;
        };
        ReleaseSRWLockExclusive(&self.srw);
        return id;
    }

    /// UI 线程每帧调一次：有完成的任务就给一条，没有就 null（**不阻塞**）。
    pub fn take(self: *Worker) ?Result {
        AcquireSRWLockExclusive(&self.srw);
        defer ReleaseSRWLockExclusive(&self.srw);
        if (self.done.items.len == 0) return null;
        return self.done.orderedRemove(0);
    }

    /// 排队中 + 已完成未取走的总数（UI 拿来决定要不要画个转圈）
    pub fn inflight(self: *Worker) usize {
        AcquireSRWLockExclusive(&self.srw);
        defer ReleaseSRWLockExclusive(&self.srw);
        return self.jobs.items.len + self.done.items.len;
    }

    /// 停线程并释放所有残留（未取走的结果会一起释放）
    pub fn deinit(self: *Worker) void {
        AcquireSRWLockExclusive(&self.srw);
        self.stop = true;
        ReleaseSRWLockExclusive(&self.srw);

        if (self.thread) |t| t.join();
        self.thread = null;

        for (self.jobs.items) |*j| j.deinit(self.alloc);
        self.jobs.deinit(self.alloc);
        for (self.done.items) |*r| r.deinit(self.alloc);
        self.done.deinit(self.alloc);
    }

    fn loop(self: *Worker) void {
        // Session 在**本线程**创建，也只在本线程使用
        var sess: ?net.Session = net.Session.init(self.alloc) catch null;
        defer if (sess) |*s| s.deinit();

        while (true) {
            AcquireSRWLockExclusive(&self.srw);
            const queued = self.jobs.items.len;
            const stopping = self.stop;
            var job: ?Job = null;
            if (queued > 0) job = self.jobs.orderedRemove(0);
            ReleaseSRWLockExclusive(&self.srw);

            // 没活干：先看是否要停，否则睡一小会儿再来看（不持锁睡）
            if (job == null) {
                if (stopping) return;
                Sleep(idle_poll_ms);
                continue;
            }

            var j = job.?;
            defer j.deinit(self.alloc);
            const res = self.runJob(if (sess) |*s| s else null, &j);
            AcquireSRWLockExclusive(&self.srw);
            var wake: usize = 0;
            if (self.done.append(self.alloc, res)) |_| {
                wake = self.wake_hwnd;
            } else |_| {
                var tmp = res;
                tmp.deinit(self.alloc);
            }
            ReleaseSRWLockExclusive(&self.srw);
            // 必须出锁之后再 post：窗口过程在 UI 线程上跑，进锁的瞬间 take() 会撞上同一个 SRW。
            if (wake != 0) _ = win32.PostMessageW(@ptrFromInt(wake), wake_msg, 0, 0);
        }
    }

    fn runJob(self: *Worker, sess: ?*net.Session, job: *Job) Result {
        var res: Result = .{ .id = job.id, .tag = job.tag };
        const s = sess orelse {
            res.err = error.WinHttpFailed;
            return res;
        };

        var hs: [max_headers][]const u8 = undefined;
        for (job.hdrs[0..job.hn], 0..) |h, i| hs[i] = h;

        const r = s.request(self.alloc, .{
            .method = job.method,
            .url = job.url,
            .headers = hs[0..job.hn],
            .body = job.body,
            .max_bytes = job.max_bytes,
            .timeout_ms = job.timeout_ms,
        }) catch |e| {
            res.err = e;
            return res;
        };

        res.status = r.status;
        res.truncated = r.truncated;
        res.rate_limit = r.rate_limit;
        res.rate_remaining = r.rate_remaining;
        res.rate_reset = r.rate_reset;
        res.has_next_page = r.has_next_page;
        res.body = r.body;
        if (r.set_cookie.len > 0) self.alloc.free(r.set_cookie);
        return res;
    }
};

const testing = std.testing;

test "没投递就 take 是 null，inflight 是 0" {
    var w = Worker.init(testing.allocator);
    try testing.expect(w.take() == null);
    try testing.expectEqual(@as(usize, 0), w.inflight());
}

test "坏 URL 由工作线程返回错误，主线程不阻塞" {
    var w = Worker.init(testing.allocator);
    defer w.deinit();
    try w.start();

    _ = try w.submit(.{ .url = "not-a-url", .tag = 7 });

    // 主线程自旋等结果（真实客户端里这里是"每帧 take 一次"）
    var waited_ms: u32 = 0;
    var got: ?Result = null;
    while (waited_ms < 5_000) : (waited_ms += 10) {
        if (w.take()) |r| {
            got = r;
            break;
        }
        Sleep(10);
    }

    var r = got orelse return error.Timeout;
    defer r.deinit(testing.allocator);

    try testing.expect(r.err != null);
    try testing.expectEqual(net.Error.BadUrl, r.err.?);
    try testing.expectEqual(@as(u32, 7), r.tag);
    try testing.expect(!r.ok());
}

test "wake_msg 就是 WM_APP + 1，默认不唤醒（老行为）" {
    // 0x8001：`app.zig` 的窗口过程只把这一条当成"出一帧"（`WM_APP_WAKE => hookEvent(.wake)`）
    try testing.expectEqual(@as(u32, 0x8001), wake_msg);
    const w = Worker.init(testing.allocator);
    try testing.expectEqual(@as(usize, 0), w.wake_hwnd);
}

test "wake_hwnd 填了无效句柄也不影响取结果" {
    var w = Worker.init(testing.allocator);
    defer w.deinit();
    // 0xDEAD 不是任何窗口：PostMessageW 只会返回 0，结果队列该照常工作
    w.wake_hwnd = 0xDEAD;
    try w.start();
    _ = try w.submit(.{ .url = "not-a-url", .tag = 9 });

    var waited_ms: u32 = 0;
    var got: ?Result = null;
    while (waited_ms < 5_000) : (waited_ms += 10) {
        if (w.take()) |r| {
            got = r;
            break;
        }
        Sleep(10);
    }

    var r = got orelse return error.Timeout;
    defer r.deinit(testing.allocator);
    try testing.expectEqual(net.Error.BadUrl, r.err.?);
    try testing.expectEqual(@as(u32, 9), r.tag);
}

test "超过 8 条请求头直接拒绝，不拷贝半截" {
    var w = Worker.init(testing.allocator);
    const hs = [_][]const u8{ "a: 1", "b: 2", "c: 3", "d: 4", "e: 5", "f: 6", "g: 7", "h: 8", "i: 9" };
    try testing.expectError(error.TooManyHeaders, w.submit(.{ .url = "http://x/", .headers = &hs }));
}
