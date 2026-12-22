//! DPAPI：用**当前 Windows 用户**的凭据加密/解密小块数据（token 落盘专用）。
//!
//! 只包 `CryptProtectData` / `CryptUnprotectData`，并且一律带
//! `CRYPTPROTECT_UI_FORBIDDEN`：后台线程和 session 0（无桌面）里也绝不弹系统提示框，
//! 失败就返回错误，由调用方决定是提示重登还是稍后重试。
//!
//! 密文与机器+用户绑定：换用户、换机器解不开，这是特性不是缺陷——
//! 所以拿不到 token 时按"未登录"处理，不要去猜。

const std = @import("std");

pub const Error = error{
    /// 加密失败（空输入、系统拒绝、内存不足都走这里）
    ProtectFailed,
    /// 解密失败（换用户/换机器/密文损坏）
    UnprotectFailed,
    OutOfMemory,
};

/// 不弹任何 UI：这是后台线程能安全调用的前提
const CRYPTPROTECT_UI_FORBIDDEN: u32 = 0x0000_0001;

const DataBlob = extern struct {
    cb_data: u32,
    pb_data: ?[*]u8,
};

extern "crypt32" fn CryptProtectData(
    p_data_in: *const DataBlob,
    sz_data_descr: ?[*:0]const u16,
    p_optional_entropy: ?*const DataBlob,
    pv_reserved: ?*anyopaque,
    p_prompt_struct: ?*anyopaque,
    dw_flags: u32,
    p_data_out: *DataBlob,
) callconv(.winapi) i32;

extern "crypt32" fn CryptUnprotectData(
    p_data_in: *const DataBlob,
    ppsz_data_descr: ?*?[*:0]u16,
    p_optional_entropy: ?*const DataBlob,
    pv_reserved: ?*anyopaque,
    p_prompt_struct: ?*anyopaque,
    dw_flags: u32,
    p_data_out: *DataBlob,
) callconv(.winapi) i32;

extern "kernel32" fn LocalFree(h: ?*anyopaque) callconv(.winapi) ?*anyopaque;

/// 加密。返回的内存归调用方，用同一个 allocator 释放。
pub fn protect(alloc: std.mem.Allocator, plain: []const u8) Error![]u8 {
    if (plain.len == 0) return error.ProtectFailed;

    var in: DataBlob = .{
        .cb_data = @intCast(plain.len),
        .pb_data = @constCast(plain.ptr),
    };
    var out: DataBlob = .{ .cb_data = 0, .pb_data = null };

    if (CryptProtectData(&in, null, null, null, null, CRYPTPROTECT_UI_FORBIDDEN, &out) == 0) {
        return error.ProtectFailed;
    }
    defer _ = LocalFree(out.pb_data);

    const bytes = out.pb_data orelse return error.ProtectFailed;
    return alloc.dupe(u8, bytes[0..out.cb_data]);
}

/// 解密。返回的内存归调用方，用同一个 allocator 释放。
pub fn unprotect(alloc: std.mem.Allocator, blob: []const u8) Error![]u8 {
    if (blob.len == 0) return error.UnprotectFailed;

    var in: DataBlob = .{
        .cb_data = @intCast(blob.len),
        .pb_data = @constCast(blob.ptr),
    };
    var out: DataBlob = .{ .cb_data = 0, .pb_data = null };

    // 第二个参数传 null：不要系统给的可读描述串，省一次 LocalFree
    if (CryptUnprotectData(&in, null, null, null, null, CRYPTPROTECT_UI_FORBIDDEN, &out) == 0) {
        return error.UnprotectFailed;
    }
    defer _ = LocalFree(out.pb_data);

    const bytes = out.pb_data orelse return error.UnprotectFailed;
    return alloc.dupe(u8, bytes[0..out.cb_data]);
}

test "空输入直接拒绝，不去调系统" {
    const testing = std.testing;
    try testing.expectError(error.ProtectFailed, protect(testing.allocator, ""));
    try testing.expectError(error.UnprotectFailed, unprotect(testing.allocator, ""));
}

test "密文不是明文，且能原样解回" {
    const testing = std.testing;
    const plain = "ghp_example_token_0123456789";

    const blob = try protect(testing.allocator, plain);
    defer testing.allocator.free(blob);

    try testing.expect(blob.len > plain.len);
    try testing.expect(!std.mem.eql(u8, blob, plain));

    const back = try unprotect(testing.allocator, blob);
    defer testing.allocator.free(back);
    try testing.expectEqualStrings(plain, back);
}
