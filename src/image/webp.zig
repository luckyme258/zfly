//! libwebp 的薄壳（C 侧三个口子在 `third_party/libwebp/webp_shim.c`）。
//!
//! 单独成文件是为了能整块跳过：`build.zig` 的 `-Dwebp=false` 时不编那 30 个 C 源，
//! `decode.zig` 里对本文档的 `@import` 只出现在 comptime 为真的分支里，关掉时
//! 这里一个符号都不引用，链接期不需要 libwebp。
//!
//! 返回的像素是 C 的 malloc 出来的**压紧** RGBA8（stride = width * 4，行序自上而下），
//! 用完必须走 `free`，不能交给 Zig 的分配器。

const std = @import("std");

extern "c" fn zfly_webp_info(data: [*]const u8, len: usize, w: *c_int, h: *c_int) c_int;
extern "c" fn zfly_webp_decode(
    data: [*]const u8,
    len: usize,
    max_w: c_int,
    max_h: c_int,
    out_w: *c_int,
    out_h: *c_int,
) ?[*]u8;
extern "c" fn zfly_webp_free(p: ?*anyopaque) void;

pub const Frame = struct {
    pixels: [*]u8,
    width: u32,
    height: u32,
};

/// 是不是 WebP（`RIFF....WEBP`）。stb_image 完全不解这个格式。
pub fn isWebp(bytes: []const u8) bool {
    return bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and
        std.mem.eql(u8, bytes[8..12], "WEBP");
}

/// 只读头部拿尺寸，不解像素。
pub fn info(bytes: []const u8) ?struct { width: u32, height: u32 } {
    var w: c_int = 0;
    var h: c_int = 0;
    if (zfly_webp_info(bytes.ptr, bytes.len, &w, &h) == 0) return null;
    if (w <= 0 or h <= 0) return null;
    return .{ .width = @intCast(w), .height = @intCast(h) };
}

/// 解码；`max_w` / `max_h` 非 0 时让 libwebp 内部按比例缩到不超过它，
/// 比"先解全尺寸再 box 缩小"省一个数量级内存。失败返回 null。
pub fn decode(bytes: []const u8, max_w: u32, max_h: u32) ?Frame {
    var ow: c_int = 0;
    var oh: c_int = 0;
    const px = zfly_webp_decode(
        bytes.ptr,
        bytes.len,
        @intCast(@min(max_w, 1 << 20)),
        @intCast(@min(max_h, 1 << 20)),
        &ow,
        &oh,
    ) orelse return null;
    if (ow <= 0 or oh <= 0) {
        zfly_webp_free(@ptrCast(px));
        return null;
    }
    return .{ .pixels = px, .width = @intCast(ow), .height = @intCast(oh) };
}

pub fn free(p: [*]u8) void {
    zfly_webp_free(@ptrCast(p));
}
