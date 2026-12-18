//! 图片管线：key → 字节 →（可选）解码+缩放 → 主线程每帧取走。
//!
//! 与 `decode.zig` / `async.zig` 的分工：
//! - `decode.zig` 只解字节，不管从哪来；
//! - `async.zig` 是"给字节、还像素"的解码池；
//! - 这里是**调度层**：同一个 key 只取一次、视口内的先取、失败要退避、
//!   每帧只交付有限张、滑走的请求能丢掉。
//!
//! 边界（刻意画死）：**不碰网络策略，也不做磁盘缓存**。
//! "怎么拿到字节"（cookie / Referer / UA / 走哪个 CDN）由产品注入 `Fetcher`；
//! 框架只保证"同一个 key 不会同时取两遍、取回来的不会白取"。
//!
//! 所有权：
//! - `Fetcher` 返回的 `[]u8` 必须由它拿到的 allocator 分配，管线接管并负责释放；
//! - `Done` 是**引用计数**的：同 key 的多个等待者各拿一个 `Done`，
//!   共用同一份像素/字节，最后一个 `Done.deinit()` 才真正释放。
//!
//! 线程：`init(alloc, n)` 拉起 n 条取图线程（0..8）。取图在锁外做，解码/缩放也在锁外做，
//! 所以主线程的 `request` / `poll` 不会被一张 1920×1080 的缩图卡住。

const std = @import("std");
const decode = @import("decode.zig");

/// 线程内睡眠：0.17 的 std.Io.sleep 要 Io 实例，工作线程用不起（同 async.zig）。
extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn GetActiveProcessorCount(group: u16) callconv(.winapi) u32;

/// 建议的取图线程数 = 物理核数，夹在 1..4。
///
/// **别开超过核数**：真机实测（2 核 A4-5300）开 4 条时，主线程会被挤掉一整个时间片，
/// 有一次 `poll` 量到 118 ms；开 2 条时最长 31 µs。取图是 CPU/内存活，
/// 线程数超过核数只会让主线程更难抢到 CPU。
pub fn suggestedThreads() u8 {
    const n = GetActiveProcessorCount(0xFFFF); // ALL_PROCESSOR_GROUPS
    if (n == 0) return 1;
    return @intCast(@min(n, 4));
}

/// 自旋锁（0.17 没有 std.Thread.Mutex）。临界区只动表里几个字段，不长。
const Spin = struct {
    locked: std.atomic.Value(bool) = .init(false),

    fn lock(s: *Spin) void {
        var tries: u32 = 0;
        while (s.locked.swap(true, .acquire)) {
            tries +%= 1;
            if (tries < 64) {
                while (s.locked.load(.monotonic)) std.atomic.spinLoopHint();
            } else {
                // 纯 test-and-set 在 4~8 条取图线程下会把主线程饿死。
                // 这里只能"让出时间片"（`std.Thread.yield`）；
                // 用 `Sleep(0)` 会让每次抢锁都赔掉一整个时间片，实测把 8×8 的图拖到 8 ms 一张。
                std.Thread.yield() catch {};
            }
        }
    }

    fn unlock(s: *Spin) void {
        s.locked.store(false, .release);
    }
};

/// 同时在册的请求上限（含在途、已完成未取）。
pub const max_entries: usize = 256;
pub const max_threads: usize = 8;
pub const max_key_len: usize = 512;
/// 失败记录的槽数（只存 key 的哈希，不存 key 本身）。
const fail_slots: usize = 64;
const fail_base_ms: u64 = 2000;
const fail_max_ms: u64 = 30_000;

/// 请求句柄。0 保留为"无效"。
pub const Handle = u32;

pub const Error = error{
    EmptyKey,
    KeyTooLong,
    /// 表满（256 条在册都没回收）。
    TableFull,
    /// `deinit` 之后还提交。
    Closed,
    /// 这个 key 失败过，还在冷却期。**不要立刻重试**，先摆占位等下一轮。
    CoolingDown,
    /// 没注入 `Fetcher` 就提交。
    NoFetcher,
};

/// 取字节。`alloc` 是管线自己的分配器 —— 返回的字节由管线接管释放。
pub const Fetcher = *const fn (ctx: ?*anyopaque, alloc: std.mem.Allocator, key: []const u8) anyerror![]u8;

pub const Options = struct {
    key: []const u8,
    /// 越小越先取：视口内 0，预取 1。
    prio: u8 = 1,
    /// 解码后不超过这个尺寸（等比、只缩不放）。0 = 不限。
    max_w: u32 = 0,
    max_h: u32 = 0,
    /// 在管线里就解码（true）/ 只交付原始字节（false）。
    /// 产品自己有解码流程时置 false，管线只当调度。
    decode: bool = true,
};

pub const Value = union(enum) {
    /// 已解好（可能已缩到 max_w × max_h）的像素。
    pixels: decode.Decoded,
    /// 原始字节（`decode = false`）。归这枚 `Done`。
    bytes: []u8,
    /// 取图或解码失败。冷却期内不会反复重试。
    failed: anyerror,
};

/// 同 key 共享的一份结果。`refs` = 条目的 1 个引用 + 已发出的每个 `Done` 各 1 个。
const Shared = struct {
    alloc: std.mem.Allocator,
    refs: u16,
    key: []u8,
    value: Value,
};

fn freeValue(alloc: std.mem.Allocator, v: Value) void {
    switch (v) {
        .pixels => |d| d.deinit(),
        .bytes => |b| alloc.free(b),
        .failed => {},
    }
}

fn dropRef(s: *Shared) void {
    s.refs -= 1;
    if (s.refs != 0) return;
    freeValue(s.alloc, s.value);
    s.alloc.free(s.key);
    s.alloc.destroy(s);
}

/// 主线程拿到的一张图（或一条失败）。用完必须 `deinit()`。
///
/// **像素归谁**（消费方必读）：`value()` 里的 `.pixels` 是 `decode.Decoded`，
/// `scaled == true` 那份是 `page_allocator` 的，`scaled == false` 那份是 **stb 的**——
/// 后者不能 `std.heap.page_allocator.free`，抄个指针存自己槽位里迟早 `free of invalid memory`。
/// 想留住像素就调 `copyPixels`（复制到你自己的分配器），别抄指针。
pub const Done = struct {
    handle: Handle,
    prio: u8,
    shared: *Shared,

    pub fn key(self: Done) []const u8 {
        return self.shared.key;
    }

    pub fn value(self: Done) Value {
        return self.shared.value;
    }

    /// 把像素**复制**一份到你自己的分配器，`Done` 照常 `deinit()`。
    ///
    /// 为什么是复制、不是把 `Decoded` 转手：同一个 key 的多个 `Done` 共用一份像素
    /// （引用计数），把所有权交给其中一个等待者，另一个就会读到已释放的内存。
    /// 复制代价是 `w*h*4` 字节一次 memcpy（480×270 ≈ 0.5 MB，0.2 ms 量级），
    /// 比"每人各自 dupe 一遍、再各自猜该用哪个分配器还"省事也安全。
    ///
    /// 返回的 `Decoded.scaled` 恒为 `true`（内存是你的 `alloc` 给的，`deinit()` 直接还给你）。
    /// 不是像素结果（`.bytes` / `.failed`）时返回 `error.NotPixels`。
    pub fn copyPixels(self: Done, alloc: std.mem.Allocator) !decode.Decoded {
        return switch (self.shared.value) {
            .pixels => |d| blk: {
                const buf = try alloc.alloc(u8, d.pixels.len);
                @memcpy(buf, d.pixels);
                break :blk .{
                    .width = d.width,
                    .height = d.height,
                    .pixels = buf,
                    .scaled = true,
                    .owner = alloc,
                };
            },
            else => error.NotPixels,
        };
    }

    /// 归还这一份引用；最后一个引用到齐才真正释放像素/字节。
    pub fn deinit(self: Done) void {
        dropRef(self.shared);
    }
};

const State = enum {
    /// 排队等取
    queued,
    /// 线程正在取（此时 `release` 只做标记，不回收条目：key 还要给线程用）
    fetching,
    /// 结果已就绪，等主线程 poll
    ready,
    /// 已无人等待，取图线程收尾时回收
    dropped,
};

const Entry = struct {
    key: []u8,
    handle: Handle,
    seq: u32,
    prio: u8,
    max_w: u32,
    max_h: u32,
    decode: bool,
    state: State = .queued,
    /// 还没取走 / 还没 release 的等待者数
    waiters: u16 = 1,
    /// 就绪后的结果（条目自己持 1 个引用）
    shared: ?*Shared = null,
};

const Fail = struct {
    h: u64 = 0,
    fails: u8 = 0,
    until: u64 = 0,
};

pub const Stat = struct {
    /// 表里在册的条目
    entries: usize = 0,
    queued: usize = 0,
    fetching: usize = 0,
    ready: usize = 0,
};

pub const Pipe = struct {
    alloc: std.mem.Allocator,
    spin: Spin = .{},
    entries: [max_entries]?Entry = @splat(null),
    fetcher: ?Fetcher = null,
    fetch_ctx: ?*anyopaque = null,
    threads: [max_threads]?std.Thread = @splat(null),
    thread_n: u8 = 0,
    closing: bool = false,
    next_handle: Handle = 1,
    next_seq: u32 = 1,
    fails: [fail_slots]Fail = @splat(Fail{}),
    /// 测试用：把时钟钉住，让退避可复现。null = 用 GetTickCount64。
    now_override: ?u64 = null,

    fn nowMs(self: *const Pipe) u64 {
        return self.now_override orelse GetTickCount64();
    }

    /// 在调用方栈/堆上初始化。`thread_n` 取 0..8；0 只用于单测（手动驱动）。
    pub fn init(self: *Pipe, alloc: std.mem.Allocator, thread_n: u8) !void {
        self.* = .{ .alloc = alloc };
        const n: u8 = @min(thread_n, @as(u8, max_threads));
        var i: u8 = 0;
        while (i < n) : (i += 1) {
            self.threads[i] = std.Thread.spawn(.{}, workerMain, .{self}) catch |e| {
                std.debug.print("[pipe] 取图线程只起来了 {d} 条：{s}\n", .{ i, @errorName(e) });
                break;
            };
            self.thread_n = i + 1;
        }
    }

    pub fn deinit(self: *Pipe) void {
        self.spin.lock();
        self.closing = true;
        self.spin.unlock();

        for (&self.threads) |*t| {
            if (t.*) |th| {
                th.join();
                t.* = null;
            }
        }
        self.thread_n = 0;

        for (&self.entries) |*slot| {
            const e = if (slot.*) |*p| p else continue;
            if (e.shared) |s| dropRef(s); // 没人取走的结果在这里释放
            self.alloc.free(e.key);
            slot.* = null;
        }
    }

    /// 注入取字节的方式。可以随时换（挂上之后的请求走新的那个）。
    pub fn setFetcher(self: *Pipe, ctx: ?*anyopaque, f: Fetcher) void {
        self.spin.lock();
        defer self.spin.unlock();
        self.fetch_ctx = ctx;
        self.fetcher = f;
    }

    /// 提交一条请求。同 key 在途/已就绪会合并，返回**同一个** Handle。
    ///
    /// 注意：合并意味着 `max_w/max_h/decode` 以**先提交的那条**为准。
    /// 同一个 key 请固定用同一个尺寸（封面墙天然如此）。
    pub fn request(self: *Pipe, o: Options) Error!Handle {
        if (o.key.len == 0) return error.EmptyKey;
        if (o.key.len > max_key_len) return error.KeyTooLong;

        self.spin.lock();
        if (self.closing) {
            self.spin.unlock();
            return error.Closed;
        }
        if (self.fetcher == null) {
            self.spin.unlock();
            return error.NoFetcher;
        }
        switch (self.lookLocked(o.key)) {
            .hit => |idx| {
                const h = self.mergeLocked(idx);
                self.spin.unlock();
                return h;
            },
            .cooling => {
                self.spin.unlock();
                return error.CoolingDown;
            },
            .none => {},
        }
        self.spin.unlock();

        // 分配 key 放在锁外（allocator 可能有自己的锁）
        const key = self.alloc.dupe(u8, o.key) catch return error.TableFull;

        self.spin.lock();
        // 竞态复检：刚才那一下可能已经有别的线程插了同 key
        switch (self.lookLocked(key)) {
            .hit => |idx| {
                const h = self.mergeLocked(idx);
                self.spin.unlock();
                self.alloc.free(key);
                return h;
            },
            .cooling => {
                self.spin.unlock();
                self.alloc.free(key);
                return error.CoolingDown;
            },
            .none => {},
        }
        const idx = self.emptySlotLocked() orelse {
            self.spin.unlock();
            self.alloc.free(key);
            return error.TableFull;
        };
        const handle = self.next_handle;
        self.next_handle +%= 1;
        if (self.next_handle == 0) self.next_handle = 1;
        self.entries[idx] = .{
            .key = key,
            .handle = handle,
            .seq = self.nextSeqLocked(),
            .prio = o.prio,
            .max_w = o.max_w,
            .max_h = o.max_h,
            .decode = o.decode,
        };
        self.spin.unlock();
        return handle;
    }

    /// 撤销一条请求。若它还在途，结果回来时直接丢弃（不写槽、不占显存）。
    pub fn release(self: *Pipe, h: Handle) void {
        if (h == 0) return;
        self.spin.lock();
        defer self.spin.unlock();
        var i: usize = 0;
        while (i < max_entries) : (i += 1) {
            const e = if (self.entries[i]) |*p| p else continue;
            if (e.handle != h) continue;
            if (e.waiters > 0) e.waiters -= 1;
            if (e.waiters != 0) return;
            switch (e.state) {
                .queued, .ready => self.retireLocked(i),
                .fetching => e.state = .dropped,
                .dropped => {},
            }
            return;
        }
    }

    /// 主线程每帧调一次：把就绪结果装进 `out`，返回装了几条。
    /// 限量由调用方给（`out.len`）—— 这就是"每帧最多上 2 张"的落点。
    pub fn poll(self: *Pipe, out: []Done) usize {
        var n: usize = 0;
        if (out.len == 0) return 0;
        self.spin.lock();
        defer self.spin.unlock();
        var i: usize = 0;
        while (i < max_entries and n < out.len) : (i += 1) {
            const e = if (self.entries[i]) |*p| p else continue;
            if (e.state != .ready or e.waiters == 0) continue;
            const s = e.shared orelse {
                self.retireLocked(i);
                continue;
            };
            s.refs += 1;
            out[n] = .{ .handle = e.handle, .prio = e.prio, .shared = s };
            n += 1;
            e.waiters -= 1;
            if (e.waiters == 0) self.retireLocked(i);
        }
        return n;
    }

    pub fn stat(self: *Pipe) Stat {
        self.spin.lock();
        defer self.spin.unlock();
        var st = Stat{};
        for (&self.entries) |*slot| {
            const e = if (slot.*) |*p| p else continue;
            st.entries += 1;
            switch (e.state) {
                .queued => st.queued += 1,
                .fetching, .dropped => st.fetching += 1,
                .ready => st.ready += 1,
            }
        }
        return st;
    }

    // ---------------------------------------------------------------- 内部

    const Look = union(enum) { hit: usize, cooling, none };

    fn lookLocked(self: *Pipe, key: []const u8) Look {
        for (&self.entries, 0..) |*slot, i| {
            const e = if (slot.*) |*p| p else continue;
            // `.dropped` = 等待者已经全 release 掉、结果回来就要丢的条目。它**绝不能合并**：
            // 取图线程收尾时看到 dropped 会直接 retire，合并进来的等待者永远等不到 `Done`，
            // 那一格就永久占位（"滑出去又滑回来"就会踩到）。
            // 当作"没这个 key"，新起一条——原来的那条线程收完自己会退休。
            if (e.state == .dropped) continue;
            if (std.mem.eql(u8, e.key, key)) return .{ .hit = i };
        }
        // 条目可能已回收，失败史还在：同 key 在冷却期内不再打网络
        if (self.coolingUntilLocked(keyHash(key))) |until| {
            if (self.nowMs() < until) return .cooling;
        }
        return .none;
    }

    fn mergeLocked(self: *Pipe, idx: usize) Handle {
        const e = &self.entries[idx].?;
        // 防御：`lookLocked` 已经跳过 dropped，走到这里还是 dropped 就是逻辑错了，
        // 宁可当成新请求也不要给一个永远不回来的句柄。
        std.debug.assert(e.state != .dropped);
        e.waiters += 1;
        return e.handle;
    }

    fn nextSeqLocked(self: *Pipe) u32 {
        const s = self.next_seq;
        self.next_seq +%= 1;
        if (self.next_seq == 0) self.next_seq = 1;
        return s;
    }

    fn emptySlotLocked(self: *Pipe) ?usize {
        for (&self.entries, 0..) |*slot, i| {
            if (slot.* == null) return i;
        }
        return null;
    }

    fn retireLocked(self: *Pipe, idx: usize) void {
        if (self.entries[idx]) |e| {
            if (e.shared) |s| dropRef(s);
            self.alloc.free(e.key);
            self.entries[idx] = null;
        }
    }

    /// 排在最前面的待取条目：prio 小的先，同 prio 按提交顺序。
    fn pickLocked(self: *Pipe) ?usize {
        var best: ?usize = null;
        for (&self.entries, 0..) |*slot, i| {
            const e = if (slot.*) |*p| p else continue;
            if (e.state != .queued) continue;
            if (best) |bi| {
                const b = &self.entries[bi].?;
                if (e.prio > b.prio) continue;
                if (e.prio == b.prio and e.seq > b.seq) continue;
            }
            best = i;
        }
        return best;
    }

    fn coolingUntilLocked(self: *const Pipe, h: u64) ?u64 {
        for (self.fails) |f| {
            if (f.h == h and f.fails > 0) return f.until;
        }
        return null;
    }

    fn clearFailLocked(self: *Pipe, h: u64) void {
        for (&self.fails) |*f| {
            if (f.h == h and f.fails > 0) f.* = .{};
        }
    }

    fn noteFailLocked(self: *Pipe, h: u64) void {
        var hit: ?usize = null;
        var empty: ?usize = null;
        var oldest: usize = 0;
        for (&self.fails, 0..) |*f, i| {
            if (f.h == h and f.fails > 0) hit = i;
            if (f.fails == 0 and empty == null) empty = i;
            if (f.until < self.fails[oldest].until) oldest = i;
        }
        if (hit) |i| {
            const n: u8 = @min(self.fails[i].fails + 1, 6);
            self.fails[i].fails = n;
            self.fails[i].until = self.nowMs() + backoffMs(n);
        } else {
            const i = empty orelse oldest;
            self.fails[i] = .{ .h = h, .fails = 1, .until = self.nowMs() + backoffMs(1) };
        }
    }

    /// 连续失败 n 次的冷却时长：2s、4s、8s、16s、30s（封顶）。
    fn backoffMs(n: u8) u64 {
        const sh: u6 = @intCast(@min(if (n == 0) 0 else n - 1, 4));
        return @min(fail_base_ms << sh, fail_max_ms);
    }
};

fn keyHash(key: []const u8) u64 {
    return std.hash.Wyhash.hash(0x7a636174, key);
}

fn workerMain(self: *Pipe) void {
    while (true) {
        var idx: usize = 0;
        var has = false;

        self.spin.lock();
        if (self.closing) {
            self.spin.unlock();
            return;
        }
        if (self.pickLocked()) |i| {
            idx = i;
            has = true;
            self.entries[i].?.state = .fetching;
        }
        self.spin.unlock();

        if (!has) {
            Sleep(1);
            continue;
        }

        // 取图：锁外做。此刻条目不回收（release 只标 dropped），key 仍有效。
        const key = self.entries[idx].?.key;
        const e0 = &self.entries[idx].?;
        const max_w = e0.max_w;
        const max_h = e0.max_h;
        const want_decode = e0.decode;

        const got: anyerror![]u8 = if (self.fetcher) |f|
            f(self.fetch_ctx, self.alloc, key)
        else
            error.NoFetcher;

        // 解码/缩放也在锁外做（一张 1080p 缩图几十毫秒，不能挡住主线程的 poll）
        var value: Value = .{ .failed = error.Unknown };
        if (got) |bytes| {
            if (want_decode) {
                const d = if (max_w != 0 and max_h != 0)
                    decode.decodeScaledRGBA8(bytes, max_w, max_h)
                else
                    decode.decodeRGBA8(bytes);
                self.alloc.free(bytes);
                value = if (d) |dd| .{ .pixels = dd } else |err| .{ .failed = err };
            } else {
                value = .{ .bytes = bytes };
            }
        } else |err| {
            value = .{ .failed = err };
        }

        // 分配放在锁外：`page_allocator` 的 mmap 可能几毫秒，
        // 持锁做就会把主线程的 poll 卡成几十甚至上百毫秒。
        const sd = self.alloc.create(Shared) catch {
            freeValue(self.alloc, value);
            self.spin.lock();
            self.entries[idx].?.state = .queued;
            self.spin.unlock();
            Sleep(1);
            continue;
        };
        const key_copy = self.alloc.dupe(u8, key) catch {
            self.alloc.destroy(sd);
            freeValue(self.alloc, value);
            self.spin.lock();
            self.entries[idx].?.state = .queued;
            self.spin.unlock();
            Sleep(1);
            continue;
        };
        sd.* = .{ .alloc = self.alloc, .refs = 1, .key = key_copy, .value = value };

        self.spin.lock();
        const e = &self.entries[idx].?;
        if (e.state == .dropped or self.closing or e.waiters == 0) {
            self.spin.unlock();
            freeValue(self.alloc, value);
            self.alloc.free(key_copy);
            self.alloc.destroy(sd);
            self.spin.lock();
            self.retireLocked(idx);
            self.spin.unlock();
            continue;
        }

        switch (value) {
            .failed => self.noteFailLocked(keyHash(e.key)),
            else => self.clearFailLocked(keyHash(e.key)),
        }
        e.shared = sd;
        e.state = .ready;
        self.spin.unlock();
    }
}

// ---------------------------------------------------------------- tests

const quad_png = @embedFile("testdata/quad.png");

const FakeCtx = struct {
    hits: u32 = 0,
    fail: bool = false,
    payload: []const u8 = quad_png,
};

fn fakeFetch(ctx: ?*anyopaque, alloc: std.mem.Allocator, key: []const u8) anyerror![]u8 {
    _ = key;
    const c: *FakeCtx = @ptrCast(@alignCast(ctx.?));
    c.hits += 1;
    if (c.fail) return error.FetchBoom;
    return alloc.dupe(u8, c.payload);
}

/// 等最多 2 秒，收满 `want` 条或超时。返回收到几条。
fn pump(p: *Pipe, out: []Done, want: usize) usize {
    var n: usize = 0;
    var spins: usize = 0;
    while (n < want and spins < 2000) : (spins += 1) {
        n += p.poll(out[n..]);
        if (n >= want) break;
        Sleep(1);
    }
    return n;
}

test "pipe: 同 key 只取一次，两个等待者各拿一份，引用计数到 0 才释放" {
    var p: Pipe = undefined;
    try p.init(std.testing.allocator, 1);
    defer p.deinit();
    var ctx = FakeCtx{};
    p.setFetcher(&ctx, fakeFetch);

    const h1 = try p.request(.{ .key = "cover/1", .max_w = 4, .max_h = 4 });
    const h2 = try p.request(.{ .key = "cover/1", .max_w = 4, .max_h = 4 });
    try std.testing.expectEqual(h1, h2);

    var out: [4]Done = undefined;
    try std.testing.expectEqual(@as(usize, 2), pump(&p, &out, 2));
    try std.testing.expectEqual(@as(u32, 1), ctx.hits); // 合并成一次取图
    try std.testing.expectEqualStrings("cover/1", out[0].key());

    for (out[0..2]) |d| {
        const px = d.value().pixels;
        try std.testing.expectEqual(@as(u32, 4), px.width);
        try std.testing.expectEqual(@as(u32, 4), px.height);
    }
    // 两个 Done 共用同一份像素：第一个 deinit 后另一个仍可读
    out[0].deinit();
    try std.testing.expectEqual(@as(u32, 4), out[1].value().pixels.width);
    out[1].deinit();

    try std.testing.expectEqual(@as(usize, 0), p.stat().entries);
}

test "pipe: release 掉在途请求，结果不落地也不泄漏" {
    var p: Pipe = undefined;
    try p.init(std.testing.allocator, 1);
    defer p.deinit();
    var ctx = FakeCtx{};
    p.setFetcher(&ctx, fakeFetch);

    const h = try p.request(.{ .key = "drop/1" });
    p.release(h);

    var out: [2]Done = undefined;
    var spins: usize = 0;
    while (spins < 50) : (spins += 1) Sleep(2);
    try std.testing.expectEqual(@as(usize, 0), p.poll(&out));
    try std.testing.expectEqual(@as(usize, 0), p.stat().entries);
}

/// 慢取图：真实线程里先置 `started` 再睡，用来把"条目正处于 fetching"这个瞬间钉住。
const SlowCtx = struct {
    started: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    hold_ms: u32 = 150,
};

fn slowFetch(ctx: ?*anyopaque, alloc: std.mem.Allocator, key: []const u8) anyerror![]u8 {
    _ = key;
    const c: *SlowCtx = @ptrCast(@alignCast(ctx.?));
    c.started.store(true, .release);
    Sleep(c.hold_ms);
    return alloc.dupe(u8, quad_png);
}

test "pipe: 在途被 release 后同 key 再 request 必须重新取，不能合进 .dropped 条目" {
    // 「滑出去 → 滑回来」就是这条路径：老条目已被 release 成 dropped，
    // 新请求要是被合并进去，句柄永远拿不到 Done，那一格永久占位。
    var p: Pipe = undefined;
    try p.init(std.testing.allocator, 1);
    defer p.deinit();
    var ctx = SlowCtx{};
    p.setFetcher(&ctx, slowFetch);

    const h1 = try p.request(.{ .key = "swipe/1", .max_w = 4, .max_h = 4 });
    var spins: usize = 0;
    while (!ctx.started.load(.acquire) and spins < 2000) : (spins += 1) Sleep(1);
    try std.testing.expect(ctx.started.load(.acquire)); // 此刻条目在 .fetching

    p.release(h1); // 等待者归零 → 条目转 .dropped，结果回来就丢
    const h2 = try p.request(.{ .key = "swipe/1", .max_w = 4, .max_h = 4 });
    try std.testing.expect(h2 != h1); // 必须是新句柄

    var out: [2]Done = undefined;
    try std.testing.expectEqual(@as(usize, 1), pump(&p, &out, 1));
    try std.testing.expectEqual(h2, out[0].handle);
    try std.testing.expectEqual(@as(u32, 4), out[0].value().pixels.width);
    out[0].deinit();

    // 两条都退休：没有永久占位的格子
    spins = 0;
    while (p.stat().entries != 0 and spins < 500) : (spins += 1) Sleep(2);
    try std.testing.expectEqual(@as(usize, 0), p.stat().entries);
}

test "pipe: copyPixels 复制一份到自己分配器，各自 deinit 不泄漏不双释放" {
    var p: Pipe = undefined;
    try p.init(std.testing.allocator, 1);
    defer p.deinit();
    var ctx = FakeCtx{};
    p.setFetcher(&ctx, fakeFetch);

    _ = try p.request(.{ .key = "copy/1", .max_w = 4, .max_h = 4 });
    var out: [1]Done = undefined;
    try std.testing.expectEqual(@as(usize, 1), pump(&p, &out, 1));

    const mine = try out[0].copyPixels(std.testing.allocator);
    try std.testing.expect(mine.scaled);
    try std.testing.expectEqual(@as(usize, 4 * 4 * 4), mine.pixels.len);
    try std.testing.expectEqual(@as(u8, mine.pixels[0]), out[0].value().pixels.pixels[0]);

    out[0].deinit(); // 框架那份先还
    mine.deinit(); // 自己那份再还：testing.allocator 会抓泄漏/双释放
}

test "pipe: 失败交付为 failed，冷却期内 request 直接 CoolingDown" {
    var p: Pipe = undefined;
    try p.init(std.testing.allocator, 1);
    defer p.deinit();
    var ctx = FakeCtx{ .fail = true };
    p.setFetcher(&ctx, fakeFetch);
    p.now_override = 10_000;

    _ = try p.request(.{ .key = "bad/1" });
    var out: [2]Done = undefined;
    try std.testing.expectEqual(@as(usize, 1), pump(&p, &out, 1));
    switch (out[0].value()) {
        .failed => |e| try std.testing.expectEqual(error.FetchBoom, e),
        else => return error.TestExpectedFailed,
    }
    out[0].deinit();

    // 条目已回收，但失败史还在 → 冷却期内不再打网络
    const before = ctx.hits;
    try std.testing.expectError(error.CoolingDown, p.request(.{ .key = "bad/1" }));
    try std.testing.expectEqual(before, ctx.hits);

    // 冷却（2s）过去，再次提交会真的去取，且失败计数翻倍 → 冷却 >= 4s
    p.now_override = 10_000 + 2_500;
    _ = try p.request(.{ .key = "bad/1" });
    try std.testing.expectEqual(@as(usize, 1), pump(&p, &out, 1));
    out[0].deinit();

    p.now_override = 10_000 + 2_500 + 3_000;
    try std.testing.expectError(error.CoolingDown, p.request(.{ .key = "bad/1" }));
}

test "pipe: prio 小的先被取，同 prio 按提交顺序" {
    var p: Pipe = undefined;
    try p.init(std.testing.allocator, 0); // 不拉线程，手动驱动选择逻辑
    defer p.deinit();
    var ctx = FakeCtx{};
    p.setFetcher(&ctx, fakeFetch);

    _ = try p.request(.{ .key = "prefetch/a", .prio = 2 });
    _ = try p.request(.{ .key = "viewport/b", .prio = 0 });
    _ = try p.request(.{ .key = "prefetch/c", .prio = 2 });

    p.spin.lock();
    const first = p.pickLocked().?;
    try std.testing.expectEqualStrings("viewport/b", p.entries[first].?.key);
    p.entries[first].?.state = .fetching;
    const second = p.pickLocked().?;
    try std.testing.expectEqualStrings("prefetch/a", p.entries[second].?.key);
    p.spin.unlock();

    try std.testing.expectEqual(@as(usize, 2), p.stat().queued);
}

test "pipe: decode=false 只交付原始字节" {
    var p: Pipe = undefined;
    try p.init(std.testing.allocator, 1);
    defer p.deinit();
    var ctx = FakeCtx{};
    p.setFetcher(&ctx, fakeFetch);

    _ = try p.request(.{ .key = "raw/1", .decode = false });
    var out: [2]Done = undefined;
    try std.testing.expectEqual(@as(usize, 1), pump(&p, &out, 1));
    defer out[0].deinit();
    const b = out[0].value().bytes;
    try std.testing.expectEqual(quad_png.len, b.len);
    try std.testing.expectEqualSlices(u8, quad_png, b);
}

test "pipe: 空 key、没 fetcher、表满都是明确错误" {
    var p: Pipe = undefined;
    try p.init(std.testing.allocator, 0);
    defer p.deinit();

    try std.testing.expectError(error.EmptyKey, p.request(.{ .key = "" }));
    try std.testing.expectError(error.NoFetcher, p.request(.{ .key = "x" }));

    var ctx = FakeCtx{};
    p.setFetcher(&ctx, fakeFetch);
    var i: usize = 0;
    var buf: [16]u8 = undefined;
    while (i < max_entries) : (i += 1) {
        const k = try std.fmt.bufPrint(&buf, "k{d}", .{i});
        _ = try p.request(.{ .key = k });
    }
    try std.testing.expectError(error.TableFull, p.request(.{ .key = "overflow" }));
}
