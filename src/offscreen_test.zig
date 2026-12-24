//! 无窗口渲染测试（tester 的最小版本）。
//!
//! 不建 HWND、不碰交换链、不需要桌面会话：只创建 device + 纹理，
//! 把 canvas 画到"假后缓冲"上，再用 staging 读回像素做断言。
//! 这样 `zig build test` 就能在 CI / 本机命令行里跑，不用开窗口判黑。
//!
//! 交换链那一层（flip、Present、DWM 合成、GetCurrentBackBufferIndex 恒 0）
//! 仍然只能在真窗口里验，不在这里。

const std = @import("std");
const dx = @import("d3d11_backend/dx.zig");

// 纯逻辑测试一并挂在这里：`zig build test` 会收集被引用文件的 test 块
test {
    _ = @import("text_edit.zig");
    _ = @import("win32/clipboard.zig");
    _ = @import("win32/ime.zig");
    _ = @import("win32/dialog.zig");
    _ = @import("win32/drop.zig");
    _ = @import("win32/uia.zig");
    _ = @import("win32/tray.zig");
    _ = @import("win32/taskbar.zig");
    _ = @import("win32/hotkey.zig");
    _ = @import("animate.zig");
    _ = @import("match.zig");
    _ = @import("filesize.zig");
    _ = @import("win32/fs.zig");
    _ = @import("win32/proc.zig");
    _ = @import("scene/diff.zig");
    _ = @import("image/decode.zig");
    _ = @import("image/async.zig");
    _ = @import("image/pipe.zig");
    _ = @import("image/fit.zig");
    _ = @import("image/qr.zig");
    // 纯逻辑：JSON 取值工具
    _ = @import("util/json.zig");
    _ = @import("player/mpv.zig");
    // 纯逻辑：外部定时器 id 分配（不建窗口）
    _ = @import("app.zig");
    // 门面：被引用就会编译 + 收集它自己的 test，门面导错东西在这里就红
    _ = @import("zfly.zig");
    // 这两个模块只被门面 re-export，懒分析下它们的 test 块不会被收集，必须显式 import 一次
    _ = @import("dpapi.zig");
    _ = @import("net_worker.zig");
    // 兼容层：环境变量别名复制的前缀比较与不覆盖语义
    _ = @import("compat_legacy.zig");
    // API 实例化自检：逼编译器分析 ViewApi 每个公开方法体（宿主擦除，框架自己不调）
    _ = @import("api_inst.zig");
}

const W: u32 = 64;
const H: u32 = 64;

const Ctx = struct {
    device: *dx.Device,
    context: *dx.Context,

    fn deinit(self: *const Ctx) void {
        _ = self.context.vtbl.Release(self.context);
        _ = self.device.vtbl.Release(self.device);
    }
};

fn createDevice() !Ctx {
    var dev: ?*dx.Device = null;
    var ctx: ?*dx.Context = null;
    var fl: u32 = 0;
    const levels = [_]u32{ dx.D3D_FEATURE_LEVEL_11_0, dx.D3D_FEATURE_LEVEL_10_0 };
    // 先硬件，没有就 WARP（CI 无 GPU 也能跑）
    var hr = dx.D3D11CreateDevice(null, dx.D3D_DRIVER_TYPE_HARDWARE, null, 0, &levels, levels.len, dx.D3D11_SDK_VERSION, &dev, &fl, &ctx);
    if (!dx.succeeded(hr)) {
        hr = dx.D3D11CreateDevice(null, dx.D3D_DRIVER_TYPE_WARP, null, 0, &levels, levels.len, dx.D3D11_SDK_VERSION, &dev, &fl, &ctx);
    }
    try std.testing.expect(dx.succeeded(hr));
    try std.testing.expect(dev != null and ctx != null);
    return .{ .device = dev.?, .context = ctx.? };
}

fn createTex(dev: *dx.Device, fmt: u32, bind: u32, usage: u32, cpu: u32, w: u32, h: u32) !*anyopaque {
    const d: dx.Texture2DDesc = .{
        .width = w,
        .height = h,
        .mip_levels = 1,
        .array_size = 1,
        .format = fmt,
        .sample_count = 1,
        .sample_quality = 0,
        .usage = usage,
        .bind_flags = bind,
        .cpu_access_flags = cpu,
        .misc_flags = 0,
    };
    var tex: ?*dx.Texture2D = null;
    const hr = dev.vtbl.CreateTexture2D(dev, &d, null, &tex);
    try std.testing.expect(dx.succeeded(hr));
    try std.testing.expect(tex != null);
    return @ptrCast(tex.?);
}

fn readPixel(ctx: *dx.Context, staging: *anyopaque, src: *anyopaque, x: u32, y: u32) ?[4]u8 {
    const box = dx.Box{ .left = x, .top = y, .front = 0, .right = x + 1, .bottom = y + 1, .back = 1 };
    ctx.vtbl.CopySubresourceRegion(ctx, staging, 0, 0, 0, 0, src, 0, @ptrCast(&box));
    var m: dx.MappedSubresource = undefined;
    const hr = ctx.vtbl.Map(ctx, staging, 0, dx.D3D11_MAP_READ, 0, &m);
    if (!dx.succeeded(hr) or m.data == null) return null;
    const p: [*]const u8 = @ptrCast(m.data.?);
    const out: [4]u8 = .{ p[0], p[1], p[2], p[3] };
    ctx.vtbl.UnMap(ctx, staging, 0);
    return out;
}

// 单块：canvas(sRGB) → 目标(UNORM) 的整屏拷贝必须真的落地
test "canvas → 单张后缓冲：整屏拷贝落地" {
    var c = try createDevice();
    defer c.deinit();

    const canvas = try createTex(c.device, dx.DXGI_FORMAT_R8G8B8A8_UNORM_SRGB, dx.D3D11_BIND_RENDER_TARGET, dx.D3D11_USAGE_DEFAULT, 0, W, H);
    defer dx.releaseUnknown(canvas);
    var rtv: ?*dx.RenderTargetView = null;
    const hr = c.device.vtbl.CreateRenderTargetView(c.device, canvas, null, &rtv);
    try std.testing.expect(dx.succeeded(hr));
    const r = rtv.?;
    defer r.release();

    const color = [4]f32{ 0.25, 0.50, 0.75, 1.0 };
    c.context.vtbl.ClearRenderTargetView(c.context, r, &color);

    const back = try createTex(c.device, dx.DXGI_FORMAT_R8G8B8A8_UNORM, 0, dx.D3D11_USAGE_DEFAULT, 0, W, H);
    defer dx.releaseUnknown(back);
    const staging = try createTex(c.device, dx.DXGI_FORMAT_R8G8B8A8_UNORM, 0, dx.D3D11_USAGE_STAGING, dx.D3D11_CPU_ACCESS_READ, 1, 1);
    defer dx.releaseUnknown(staging);

    const box = dx.Box{ .left = 0, .top = 0, .front = 0, .right = W, .bottom = H, .back = 1 };
    c.context.vtbl.CopySubresourceRegion(c.context, back, 0, 0, 0, 0, canvas, 0, @ptrCast(&box));

    const want = readPixel(c.context, staging, canvas, 8, 8) orelse return error.ReadFailed;
    const got = readPixel(c.context, staging, back, 8, 8) orelse return error.ReadFailed;
    std.debug.print("[offscreen] single: canvas={any} back={any}\n", .{ want, got });
    try std.testing.expectEqualSlices(u8, &want, &got);
}

// 三块：同一帧里从同一张 canvas 连续拷到 3 张目标，三块都必须有内容。
// 这条是本机（Radeon HD 7480D）实测会挂的用例 —— 只有最后一块落地。
test "canvas → 三张后缓冲：同帧连续拷贝都落地" {
    var c = try createDevice();
    defer c.deinit();

    const canvas = try createTex(c.device, dx.DXGI_FORMAT_R8G8B8A8_UNORM_SRGB, dx.D3D11_BIND_RENDER_TARGET, dx.D3D11_USAGE_DEFAULT, 0, W, H);
    defer dx.releaseUnknown(canvas);
    var rtv: ?*dx.RenderTargetView = null;
    const hr = c.device.vtbl.CreateRenderTargetView(c.device, canvas, null, &rtv);
    try std.testing.expect(dx.succeeded(hr));
    const r = rtv.?;
    defer r.release();

    const color = [4]f32{ 0.20, 0.40, 0.60, 1.0 };
    c.context.vtbl.ClearRenderTargetView(c.context, r, &color);

    var backs: [3]*anyopaque = undefined;
    for (&backs) |*b| b.* = try createTex(c.device, dx.DXGI_FORMAT_R8G8B8A8_UNORM, 0, dx.D3D11_USAGE_DEFAULT, 0, W, H);
    defer for (backs) |b| dx.releaseUnknown(b);
    const staging = try createTex(c.device, dx.DXGI_FORMAT_R8G8B8A8_UNORM, 0, dx.D3D11_USAGE_STAGING, dx.D3D11_CPU_ACCESS_READ, 1, 1);
    defer dx.releaseUnknown(staging);

    const box = dx.Box{ .left = 0, .top = 0, .front = 0, .right = W, .bottom = H, .back = 1 };
    for (backs) |b| c.context.vtbl.CopySubresourceRegion(c.context, b, 0, 0, 0, 0, canvas, 0, @ptrCast(&box));

    const want = readPixel(c.context, staging, canvas, 8, 8) orelse return error.ReadFailed;
    var empty_count: u32 = 0;
    for (backs, 0..) |b, i| {
        const got = readPixel(c.context, staging, b, 8, 8) orelse {
            empty_count += 1;
            continue;
        };
        std.debug.print("[offscreen] multi: back[{d}]={any} want={any}\n", .{ i, got, want });
        if (got[0] != want[0] or got[1] != want[1] or got[2] != want[2] or got[3] != want[3]) empty_count += 1;
    }
    std.debug.print("[offscreen] multi: {d}/3 块没拿到内容\n", .{empty_count});
    try std.testing.expectEqual(@as(u32, 0), empty_count);
}

// 脏区：只拷一块矩形，框内变、框外不变
test "canvas → 后缓冲：局部矩形拷贝边界正确" {
    var c = try createDevice();
    defer c.deinit();

    const canvas = try createTex(c.device, dx.DXGI_FORMAT_R8G8B8A8_UNORM_SRGB, dx.D3D11_BIND_RENDER_TARGET, dx.D3D11_USAGE_DEFAULT, 0, W, H);
    defer dx.releaseUnknown(canvas);
    var rtv: ?*dx.RenderTargetView = null;
    const hr = c.device.vtbl.CreateRenderTargetView(c.device, canvas, null, &rtv);
    try std.testing.expect(dx.succeeded(hr));
    const r = rtv.?;
    defer r.release();

    const back = try createTex(c.device, dx.DXGI_FORMAT_R8G8B8A8_UNORM, 0, dx.D3D11_USAGE_DEFAULT, 0, W, H);
    defer dx.releaseUnknown(back);
    const staging = try createTex(c.device, dx.DXGI_FORMAT_R8G8B8A8_UNORM, 0, dx.D3D11_USAGE_STAGING, dx.D3D11_CPU_ACCESS_READ, 1, 1);
    defer dx.releaseUnknown(staging);

    // 先把整屏刷成一个颜色、整屏拷一次（底色）
    const base = [4]f32{ 0.10, 0.10, 0.10, 1.0 };
    c.context.vtbl.ClearRenderTargetView(c.context, r, &base);
    const full = dx.Box{ .left = 0, .top = 0, .front = 0, .right = W, .bottom = H, .back = 1 };
    c.context.vtbl.CopySubresourceRegion(c.context, back, 0, 0, 0, 0, canvas, 0, @ptrCast(&full));

    // 再把整屏刷成另一个颜色，但只拷 (16,16)-(32,32) 那块
    const patch = [4]f32{ 0.90, 0.90, 0.90, 1.0 };
    c.context.vtbl.ClearRenderTargetView(c.context, r, &patch);
    const sub = dx.Box{ .left = 16, .top = 16, .front = 0, .right = 32, .bottom = 32, .back = 1 };
    c.context.vtbl.CopySubresourceRegion(c.context, back, 0, 16, 16, 0, canvas, 0, @ptrCast(&sub));

    const inside = readPixel(c.context, staging, back, 24, 24) orelse return error.ReadFailed;
    const outside = readPixel(c.context, staging, back, 8, 8) orelse return error.ReadFailed;
    std.debug.print("[offscreen] partial: inside={any} outside={any}\n", .{ inside, outside });
    // 框内跟着变、框外保持底色
    try std.testing.expect(!std.mem.eql(u8, &inside, &outside));
}
