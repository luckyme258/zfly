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
    // 三通道自证：1/3 子窗口分列 + 三通道均值等于同级 1x 覆盖率（懒分析下不自证就白写）
    _ = @import("dwrite_text/raster.zig");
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
    std.debug.print("[offscreen] 设备 FL=0x{x}\n", .{fl});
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

// ---- ClearType 3x1 的双源混合自证 ----
// 上屏的全部算术只有这一条：out.rgb = ink.rgb * cov.rgb + dst.rgb * (1 - cov.rgb)，
// 它必须**逐通道**成立。单通道 alpha 混合表达不了（cov 是标量），所以走 SV_Target1 +
// SRC1_COLOR / INV_SRC1_COLOR 当混合因子。这里在本机 GPU 上真画一遍再读回像素。
// 判别用例是"黑墨白底"：换成 INV_SRC_COLOR 那套写法（src 被乘进墨色）dest 因子会恒为 1，
// 底色一点都不会压暗 —— 那个错误只有这个用例能抓住。
const ct_test_src =
    \\struct VSOut { float4 pos : SV_Position; };
    \\
    \\// 全屏三角形，不用顶点缓冲
    \\VSOut vs_ct(uint id : SV_VertexID)
    \\{
    \\    float2 u = float2((id << 1) & 2, id & 2);
    \\    VSOut o;
    \\    o.pos = float4(u.x * 2.0f - 1.0f, 1.0f - u.y * 2.0f, 0.0f, 1.0f);
    \\    return o;
    \\}
    \\
    \\struct CtOut {
    \\    float4 color : SV_Target0;
    \\    float4 mask  : SV_Target1;
    \\};
    \\
    \\CtOut ps_black(VSOut i)
    \\{
    \\    CtOut o;
    \\    o.color = float4(0.0f, 0.0f, 0.0f, 1.0f);
    \\    o.mask = float4(0.8f, 0.5f, 0.2f, 1.0f);
    \\    return o;
    \\}
    \\
    \\CtOut ps_white(VSOut i)
    \\{
    \\    CtOut o;
    \\    o.color = float4(1.0f, 1.0f, 1.0f, 1.0f);
    \\    o.mask = float4(0.8f, 0.5f, 0.2f, 1.0f);
    \\    return o;
    \\}
;

/// 画一遍全屏三角形，返回 4×4 目标上 (1,1) 的像素。
/// 目标用非 sRGB 的 UNORM：混合在浮点上发生、写回不再编码，读数可以直接对表。
fn ctTestPixel(c: *const Ctx, ps_entry: [*:0]const u8, bg_v: f32, dual: bool, two_rt: bool, mask_dbg: ?*[4]u8) ![4]u8 {
    const rt = try createTex(c.device, dx.DXGI_FORMAT_R8G8B8A8_UNORM, dx.D3D11_BIND_RENDER_TARGET, dx.D3D11_USAGE_DEFAULT, 0, 4, 4);
    defer dx.releaseUnknown(rt);
    var rtv: ?*dx.RenderTargetView = null;
    try std.testing.expect(dx.succeeded(c.device.vtbl.CreateRenderTargetView(c.device, rt, null, &rtv)));
    const r = rtv.?;
    defer r.release();

    // 第二渲染目标：只是为了让"掩码有没有落图"可观测（双源模式下它其实不落图）。
    // 单独拿它当过判据会误判：真正会让人把因子取错的坑是 SRC1_* 的枚举值（14/15 是混合常量那对，
    // 正确值是 16/17），拿错时整块被刷成墨色，看起来像"掩码没接上"。
    const mask_tex = try createTex(c.device, dx.DXGI_FORMAT_R8G8B8A8_UNORM, dx.D3D11_BIND_RENDER_TARGET, dx.D3D11_USAGE_DEFAULT, 0, 4, 4);
    defer dx.releaseUnknown(mask_tex);
    var mrtv: ?*dx.RenderTargetView = null;
    try std.testing.expect(dx.succeeded(c.device.vtbl.CreateRenderTargetView(c.device, mask_tex, null, &mrtv)));
    const mr = mrtv.?;
    defer mr.release();

    const bgc = [4]f32{ bg_v, bg_v, bg_v, 1.0 };
    c.context.vtbl.ClearRenderTargetView(c.context, r, &bgc);

    const vs_blob = dx.compileBlob(ct_test_src, "vs_ct", "vs_5_0", dx.compile_flags_strict) orelse return error.VsCompile;
    defer vs_blob.release();
    const ps_blob = dx.compileBlob(ct_test_src, ps_entry, "ps_5_0", dx.compile_flags_strict) orelse return error.PsCompile;
    defer ps_blob.release();

    var vs: ?*dx.VertexShader = null;
    try std.testing.expect(dx.succeeded(c.device.vtbl.CreateVertexShader(c.device, vs_blob.ptr(), vs_blob.len(), null, &vs)));
    defer dx.releaseUnknown(@ptrCast(vs.?));
    var ps: ?*dx.PixelShader = null;
    try std.testing.expect(dx.succeeded(c.device.vtbl.CreatePixelShader(c.device, ps_blob.ptr(), ps_blob.len(), null, &ps)));
    defer dx.releaseUnknown(@ptrCast(ps.?));

    var bd: dx.BlendDesc = std.mem.zeroes(dx.BlendDesc);
    bd.alpha_to_coverage_enable = 0;
    bd.independent_blend_enable = 0;
    for (&bd.render_target) |*t| {
        t.blend_enable = 1;
        t.src_blend = if (dual) dx.D3D11_BLEND_SRC1_COLOR else dx.D3D11_BLEND_SRC_ALPHA;
        t.dest_blend = if (dual) dx.D3D11_BLEND_INV_SRC1_COLOR else dx.D3D11_BLEND_INV_SRC_ALPHA;
        t.blend_op = dx.D3D11_BLEND_OP_ADD;
        t.src_blend_alpha = dx.D3D11_BLEND_ZERO;
        t.dest_blend_alpha = dx.D3D11_BLEND_ONE;
        t.blend_op_alpha = dx.D3D11_BLEND_OP_ADD;
        t.render_target_write_mask = @intCast(dx.D3D11_COLOR_WRITE_ENABLE_ALL);
    }
    var blend: ?*dx.BlendState = null;
    try std.testing.expect(dx.succeeded(c.device.vtbl.CreateBlendState(c.device, &bd, &blend)));
    defer dx.releaseUnknown(@ptrCast(blend.?));

    const vp: dx.Viewport = .{ .top_left_x = 0, .top_left_y = 0, .width = 4, .height = 4, .min_depth = 0, .max_depth = 1 };
    const ctx = c.context;
    var rtvs: [2]?*dx.RenderTargetView = .{ r, mr };
    ctx.vtbl.OMSetRenderTargets(ctx, if (two_rt) 2 else 1, @ptrCast(&rtvs), null);
    ctx.vtbl.RSSetViewports(ctx, 1, &vp);
    ctx.vtbl.IASetInputLayout(ctx, null);
    ctx.vtbl.IASetPrimitiveTopology(ctx, dx.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    ctx.vtbl.VSSetShader(ctx, vs, null, 0);
    ctx.vtbl.PSSetShader(ctx, ps, null, 0);
    ctx.vtbl.OMSetBlendState(ctx, blend, null, 0xFFFFFFFF);
    ctx.vtbl.Draw(ctx, 3, 0);

    const staging = try createTex(c.device, dx.DXGI_FORMAT_R8G8B8A8_UNORM, 0, dx.D3D11_USAGE_STAGING, dx.D3D11_CPU_ACCESS_READ, 1, 1);
    defer dx.releaseUnknown(staging);
    if (mask_dbg) |out| {
        // 顺手把第二目标读回来：能区分"没导出 o1"和"导出成功但混合因子没吃到"
        out.* = readPixel(ctx, staging, mask_tex, 1, 1) orelse return error.ReadFailed;
    }
    return readPixel(ctx, staging, rt, 1, 1) orelse error.ReadFailed;
}

fn near255(a: u8, want: f32) bool {
    const w: i32 = @intFromFloat(@round(want * 255.0));
    return @abs(@as(i32, a) - w) <= 2;
}

test "双源混合：黑墨白底 → 逐通道 1-cov" {
    var c = try createDevice();
    defer c.deinit();
    var m: [4]u8 = .{ 0, 0, 0, 0 };
    const px = try ctTestPixel(&c, "ps_black", 1.0, true, true, &m);
    std.debug.print("[ct] 黑墨白底 cov=(0.8,0.5,0.2) → {any} mask={any}（期望 ≈ 51,128,204）\n", .{ px, m });
    try std.testing.expect(near255(px[0], 0.2));
    try std.testing.expect(near255(px[1], 0.5));
    try std.testing.expect(near255(px[2], 0.8));
}

test "双源混合：白墨黑底 → 逐通道 cov" {
    var c = try createDevice();
    defer c.deinit();
    const px = try ctTestPixel(&c, "ps_white", 0.0, true, true, null);
    std.debug.print("[ct] 白墨黑底 cov=(0.8,0.5,0.2) → {any}（期望 ≈ 204,128,51）\n", .{px});
    try std.testing.expect(near255(px[0], 0.8));
    try std.testing.expect(near255(px[1], 0.5));
    try std.testing.expect(near255(px[2], 0.2));
}

test "对照：普通 alpha 混合下同一份双源输出不成立" {
    var c = try createDevice();
    defer c.deinit();
    // 同一对 PS（第二输出的 alpha=1），普通 SRC_ALPHA 混合里 a=1 → 整片覆盖成墨色，
    // 三通道覆盖率的差异整个消失。这条是"必须要双源"的反证。
    const px = try ctTestPixel(&c, "ps_black", 1.0, false, true, null);
    std.debug.print("[ct] 对照（SRC_ALPHA）黑墨白底 → {any}（应为全 0）\n", .{px});
    try std.testing.expect(px[0] == 0 and px[1] == 0 and px[2] == 0);
}

test "双源混合：只绑一个渲染目标也成立（不必额外开图）" {
    var c = try createDevice();
    defer c.deinit();
    // 一旦混合态引用 SRC1_*，硬件就进双源模式：SV_Target1 只喂混合器、不落任何图
    // （实测把 RT1 读回来是 0）。所以后端不必为掩码多开一张全屏图，上屏只绑画布本身。
    var m: [4]u8 = .{ 0, 0, 0, 0 };
    const px = try ctTestPixel(&c, "ps_black", 1.0, true, false, &m);
    std.debug.print("[ct] 单 RT 双源：黑墨白底 → {any} mask_rt={any}（期望 ≈ 51,128,204 / 掩码不落图）\n", .{ px, m });
    try std.testing.expect(near255(px[0], 0.2));
    try std.testing.expect(near255(px[1], 0.5));
    try std.testing.expect(near255(px[2], 0.8));
}

test "产品里的 ps_ct 能编过（HLSL 语法/签名错会在这里炸）" {
    const backend = @import("d3d11_backend/backend.zig");
    const blob = dx.compileBlob(backend.shader_ct_src, "ps_ct", "ps_5_0", dx.compile_flags_strict) orelse
        return error.PsCtCompileFailed;
    defer blob.release();
    try std.testing.expect(blob.len() > 0);
    std.debug.print("[ct] ps_ct 编过：{d} 字节 DXBC\n", .{blob.len()});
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
