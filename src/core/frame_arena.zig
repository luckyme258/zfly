//! 帧 arena：每帧临时数据统一分配、帧末一次性回收（retain_capacity 复用已有块，避免反复向系统要内存）

const std = @import("std");

pub const FrameArena = struct {
    inner: std.heap.ArenaAllocator,
    peak_bytes: usize = 0,
    frame_index: u64 = 0,

    pub fn init(backing: std.mem.Allocator) FrameArena {
        return .{ .inner = std.heap.ArenaAllocator.init(backing) };
    }

    pub fn deinit(self: *FrameArena) void {
        self.inner.deinit();
    }

    /// 每帧开头调用：把上一帧的临时分配全部作废，但保留已分配的块以便复用。
    pub fn beginFrame(self: *FrameArena) void {
        _ = self.inner.reset(.retain_capacity);
        self.frame_index += 1;
        const used = self.inner.queryCapacity();
        if (used > self.peak_bytes) self.peak_bytes = used;
    }

    pub fn allocator(self: *FrameArena) std.mem.Allocator {
        return self.inner.allocator();
    }
};
