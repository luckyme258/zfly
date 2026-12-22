//! 图片解码：内存字节 → RGBA8。
//!
//! 边界：这一层**只管解码**，不碰 D3D11。解出来的 `pixels` 交给
//! `Backend.createTextureRGBA8` 上传，然后 `deinit()` 归还给 stb 自己的分配器。
//! 也就是说解码可以在工作线程做（D3D11 device 非线程安全，但 stb 与线程无关），
//! 上传必须回主线程——见 `async.zig`。
//!
//! 只支持 PNG / JPEG / WebP。前两者走 stb（`stb_impl.c` 的 `STBI_ONLY_*` 白名单），
//! WebP 走 libwebp（`webp.zig` + `third_party/libwebp`）—— 那是**可选模块**，
//! `zig build -Dwebp=false` 之后这里的 WebP 路径全部在编译期消失，WebP 字节会
//! 落到 `error.DecodeFailed`（明确失败，不会静默出灰图）。
//!
//! 像素是**未经 sRGB 解码的原始 8 位值**：上传时用 `R8G8B8A8_UNORM_SRGB`，
//! 由硬件在采样时转线性，和顶点色走同一条管线，不会二次编码（已验证的结论）。

const std = @import("std");

const c = @import("stb");

/// 单边上限。stb 能解更大的图，但 8000×8000 级已经远超 UI 需求，
/// 且解码后的 RGBA 缓冲按平方增长，先在上游挡住比事后 OOM 强。
pub const max_side: u32 = 8192;
/// 总像素上限（4000×3000 = 12M，留一倍余量）。
pub const max_pixels: u32 = 24 * 1024 * 1024;
/// 输入字节上限：未压缩 RGBA 的 1/4 都到不了这个量级，纯属防御。
pub const max_input_bytes: usize = 32 * 1024 * 1024;

pub const DecodeError = error{
    /// 空输入。
    EmptyData,
    /// 输入过大（超过 `max_input_bytes`）。
    InputTooLarge,
    /// stb 拒绝：不是 PNG/JPEG、或文件损坏、或内存不足。
    DecodeFailed,
    /// 解出来超出 `max_side` / `max_pixels`。
    TooLarge,
    /// 解出来宽或高为 0。
    EmptyImage,
    /// 缩放输出缓冲分配失败。
    OutOfMemory,
    /// `scaleRGBA8` 的入参像素数与宽高不符。
    PixelSizeMismatch,
    /// `scaleRGBA8` 拿到 0 宽/高上限：调用方应先判"要不要缩"。
    InvalidScale,
};

/// 解码结果。`deinit()` 之后像素失效。
///
/// **像素归谁，记住这一条**：
/// - `scaled = false`：这块内存是 **stb** 的（`stbi_image_free` 才能还，std 分配器不带）。
/// - `scaled = true`：是 std 分配器的，具体哪个见 `owner`（缺省 `page_allocator`）。
///
/// 消费方想把像素留在自己槽位里，**别抄指针**：先用 `copyPixels` 之类复制到自己的分配器，
/// 再让 `Decoded.deinit()` 走原来的路（消费方就踩过一次 `free of invalid memory`）。
pub const Decoded = struct {
    width: u32,
    height: u32,
    /// RGBA8 交错，行序自上而下，stride = width * 4。
    pixels: []u8,
    /// true = pixels 归 std 分配器（见 `owner`），false = 归 stb
    scaled: bool = false,
    /// `scaled = true` 时这块内存的分配者；null = `std.heap.page_allocator`
    owner: ?std.mem.Allocator = null,
    /// true = pixels 是 libwebp 外壳 malloc 出来的，只能用 `webp.free` 还
    c_free: bool = false,

    pub fn deinit(self: Decoded) void {
        if (self.c_free) {
            if (comptime webp_on) {
                webp.free(self.pixels.ptr);
            } else {
                unreachable; // 关掉 WebP 时不可能产出 c_free 的 Decoded
            }
        } else if (self.scaled) {
            const a = self.owner orelse std.heap.page_allocator;
            a.free(self.pixels);
        } else {
            c.stbi_image_free(@ptrCast(self.pixels.ptr));
        }
    }
};

/// WebP 是可选模块：`build.zig -Dwebp=false` 时 `webp.zig` 整份不进编译，
/// 这里的 `webp` 退化成空结构体——所以**所有**使用点都写成 `if (comptime webp_on)`
/// 的双分支，未选中的一侧 Zig 不做语义分析，`webp.xxx` 不会被解析。
const build_options = @import("zfly_options");
const webp_on = build_options.webp;
const webp = if (webp_on) @import("webp.zig") else struct {};

/// 是不是 WebP（RIFF....WEBP）。stb 完全不解这个格式，必须转 libwebp。
/// 关掉 `-Dwebp` 时恒为 false，WebP 会在下面按普通未知格式失败（`error.DecodeFailed`）。
pub fn isWebp(bytes: []const u8) bool {
    if (comptime webp_on) {
        return webp.isWebp(bytes);
    } else {
        return false;
    }
}

/// 只读头部拿尺寸，不解码像素（大图先量一下再决定要不要解）。
pub fn peekSize(bytes: []const u8) DecodeError!struct { width: u32, height: u32 } {
    if (bytes.len == 0) return error.EmptyData;
    if (bytes.len > max_input_bytes) return error.InputTooLarge;

    var w: c_int = 0;
    var h: c_int = 0;
    if (comptime webp_on) {
        if (webp.isWebp(bytes)) {
            const d = webp.info(bytes) orelse return error.DecodeFailed;
            if (d.width == 0 or d.height == 0) return error.EmptyImage;
            if (d.width > max_side or d.height > max_side) return error.TooLarge;
            if (@as(u64, d.width) * d.height > max_pixels) return error.TooLarge;
            return .{ .width = d.width, .height = d.height };
        }
    }
    {
        var comp: c_int = 0;
        if (c.stbi_info_from_memory(@ptrCast(bytes.ptr), @intCast(bytes.len), &w, &h, &comp) == 0)
            return error.DecodeFailed;
    }
    const wu: u32 = @intCast(w);
    const hu: u32 = @intCast(h);
    if (wu == 0 or hu == 0) return error.EmptyImage;
    if (wu > max_side or hu > max_side) return error.TooLarge;
    if (@as(u64, wu) * hu > max_pixels) return error.TooLarge;
    return .{ .width = wu, .height = hu };
}

/// 解成 RGBA8（alpha 通道：PNG 半透明保留，JPEG 恒为 255）。
pub fn decodeRGBA8(bytes: []const u8) DecodeError!Decoded {
    if (comptime webp_on) {
        if (webp.isWebp(bytes)) return decodeWebp(bytes, 0, 0);
    }
    _ = try peekSize(bytes);

    var w: c_int = 0;
    var h: c_int = 0;
    var comp: c_int = 0;
    const px = c.stbi_load_from_memory(
        @ptrCast(bytes.ptr),
        @intCast(bytes.len),
        &w,
        &h,
        &comp,
        4,
    ) orelse return error.DecodeFailed;
    errdefer c.stbi_image_free(px);

    const wu: u32 = @intCast(w);
    const hu: u32 = @intCast(h);
    const n: usize = @as(usize, wu) * @as(usize, hu) * 4;
    return .{
        .width = wu,
        .height = hu,
        .pixels = @as([*]u8, @ptrCast(px))[0..n],
    };
}

/// 解成 RGBA8，并**等比缩到不超过 `max_w × max_h`**（只缩不放）。
///
/// 为什么在上传前缩：`Backend.createTextureRGBA8` 要为每一级 mip 做一次 CPU 逐像素
/// 2×2 box + 一次 `UpdateSubresource`。1920×1080 一张原尺寸上传 = 8 MB + 2 MB + …，
/// 弱机上 12~30 ms；而卡片里它最终只显示 300×168。缩到显示尺寸后再上传，
/// 上传量降到 1/16，mip 也只在 300 宽的图上生成 —— 换算下来比"全尺寸上传"快一个量级。
///
/// 缩放用 alpha 加权 box：边缘抗锯齿的半透明像素如果把 RGB 直接平均，
/// 会朝透明像素里的黑/白渗色，看起来像一圈脏边。故 RGB 按 alpha 加权，alpha 自身取算术平均。
pub fn decodeScaledRGBA8(bytes: []const u8, max_w: u32, max_h: u32) DecodeError!Decoded {
    // WebP 直接让 libwebp 按目标尺寸解（内部走 rescaler，比"解全尺寸再 box"省一个数量级内存）
    if (comptime webp_on) {
        if (webp.isWebp(bytes)) {
            if (max_w == 0 or max_h == 0) return decodeWebp(bytes, 0, 0);
            return decodeWebp(bytes, max_w, max_h);
        }
    }
    const full = try decodeRGBA8(bytes);
    if (max_w == 0 or max_h == 0 or (full.width <= max_w and full.height <= max_h)) return full;
    const out = scaleRGBA8(full.pixels, full.width, full.height, max_w, max_h) catch |e| {
        full.deinit();
        return e;
    };
    full.deinit();
    return out;
}

/// libwebp 解码入口（`max_w/max_h` 传 0 表示不缩）。像素归 C 的 malloc，`c_free = true`。
fn decodeWebp(bytes: []const u8, max_w: u32, max_h: u32) DecodeError!Decoded {
    if (comptime webp_on) {
        if (bytes.len > max_input_bytes) return error.InputTooLarge;
        const f = webp.decode(bytes, max_w, max_h) orelse return error.DecodeFailed;

        if (f.width == 0 or f.height == 0) {
            webp.free(f.pixels);
            return error.EmptyImage;
        }
        if (f.width > max_side or f.height > max_side or
            @as(u64, f.width) * @as(u64, f.height) > max_pixels)
        {
            webp.free(f.pixels);
            return error.TooLarge;
        }
        const n: usize = @as(usize, f.width) * @as(usize, f.height) * 4;
        return .{
            .width = f.width,
            .height = f.height,
            .pixels = f.pixels[0..n],
            .c_free = true,
        };
    } else {
        // 关掉 -Dwebp 时不会有 WebP 输入走到这里；万一走了，明确报失败而不是静默出灰图。
        return error.DecodeFailed;
    }
}

/// 缩放内核：已有 RGBA8 缓冲 → 等比缩到不超过 `max_w × max_h` 的新缓冲。
/// 与编码格式无关，纯 CPU，可在工作线程里跑；返回的 `Decoded.scaled = true`，
/// 内存归 `std.heap.page_allocator`，用 `Decoded.deinit()` 还。
pub fn scaleRGBA8(src: []const u8, sw: u32, sh: u32, max_w: u32, max_h: u32) DecodeError!Decoded {
    if (sw == 0 or sh == 0) return error.EmptyImage;
    if (src.len != @as(usize, sw) * @as(usize, sh) * 4) return error.PixelSizeMismatch;
    if (max_w == 0 or max_h == 0) return error.InvalidScale;

    // 等比：取两边缩比里更小的那个，保证两个方向都不超
    const fw = @as(f64, @floatFromInt(sw));
    const fh = @as(f64, @floatFromInt(sh));
    const scale = @min(@as(f64, @floatFromInt(max_w)) / fw, @as(f64, @floatFromInt(max_h)) / fh);
    var tw: u32 = @intFromFloat(@floor(fw * scale));
    var th: u32 = @intFromFloat(@floor(fh * scale));
    if (tw == 0) tw = 1;
    if (th == 0) th = 1;
    // 浮点向下取整已不会超，但保险起见再夹一次
    tw = @min(tw, max_w);
    th = @min(th, max_h);

    const dst = std.heap.page_allocator.alloc(u8, @as(usize, tw) * @as(usize, th) * 4) catch
        return error.OutOfMemory;
    errdefer std.heap.page_allocator.free(dst);

    var y: u32 = 0;
    while (y < th) : (y += 1) {
        const y0: u32 = y * sh / th;
        const y1: u32 = @max(y0 + 1, (y + 1) * sh / th);
        var x: u32 = 0;
        while (x < tw) : (x += 1) {
            const x0: u32 = x * sw / tw;
            const x1: u32 = @max(x0 + 1, (x + 1) * sw / tw);

            var sr: u64 = 0; // Σ rgb × a
            var sg: u64 = 0;
            var sb: u64 = 0;
            var sa: u64 = 0; // Σ a
            var n: u32 = 0;
            var yy: u32 = y0;
            while (yy < y1) : (yy += 1) {
                var xx: u32 = x0;
                while (xx < x1) : (xx += 1) {
                    const i = (@as(usize, yy) * sw + xx) * 4;
                    const a: u64 = src[i + 3];
                    sr += @as(u64, src[i]) * a;
                    sg += @as(u64, src[i + 1]) * a;
                    sb += @as(u64, src[i + 2]) * a;
                    sa += a;
                    n += 1;
                }
            }
            const o = (@as(usize, y) * tw + x) * 4;
            if (sa != 0) {
                dst[o] = @intCast(sr / sa);
                dst[o + 1] = @intCast(sg / sa);
                dst[o + 2] = @intCast(sb / sa);
            } else {
                // 整块全透明：RGB 取算术平均（结果乘 alpha=0，看不见，但不能留未定义字节）
                var r: u32 = 0;
                var g: u32 = 0;
                var b: u32 = 0;
                yy = y0;
                while (yy < y1) : (yy += 1) {
                    var xx: u32 = x0;
                    while (xx < x1) : (xx += 1) {
                        const i = (@as(usize, yy) * sw + xx) * 4;
                        r += src[i];
                        g += src[i + 1];
                        b += src[i + 2];
                    }
                }
                if (n != 0) {
                    dst[o] = @intCast(r / n);
                    dst[o + 1] = @intCast(g / n);
                    dst[o + 2] = @intCast(b / n);
                }
            }
            dst[o + 3] = @intCast(sa / @max(n, 1));
        }
    }

    return .{ .width = tw, .height = th, .pixels = dst, .scaled = true };
}

// ---------------------------------------------------------------- tests
const quad_png = @embedFile("testdata/quad.png");
const quad_jpg = @embedFile("testdata/quad.jpg");

fn expectColor(px: []const u8, w: u32, x: u32, y: u32, rgb: [3]u8, tol: u8) !void {
    const i = (@as(usize, y) * w + x) * 4;
    const r = px[i];
    const g = px[i + 1];
    const b = px[i + 2];
    const dr = if (r > rgb[0]) r - rgb[0] else rgb[0] - r;
    const dg = if (g > rgb[1]) g - rgb[1] else rgb[1] - g;
    const db = if (b > rgb[2]) b - rgb[2] else rgb[2] - b;
    if (dr > tol or dg > tol or db > tol) {
        std.debug.print("像素 ({d},{d}) = ({d},{d},{d})，期望 ({d},{d},{d}) ±{d}\n", .{
            x, y, r, g, b, rgb[0], rgb[1], rgb[2], tol,
        });
        return error.ColorMismatch;
    }
}

test "PNG 解码尺寸与四象限颜色精确" {
    const d = try decodeRGBA8(quad_png);
    defer d.deinit();
    try std.testing.expectEqual(@as(u32, 8), d.width);
    try std.testing.expectEqual(@as(u32, 8), d.height);
    try std.testing.expectEqual(@as(usize, 8 * 8 * 4), d.pixels.len);
    try expectColor(d.pixels, d.width, 1, 1, .{ 230, 60, 60 }, 0);
    try expectColor(d.pixels, d.width, 6, 1, .{ 40, 60, 230 }, 0);
    try expectColor(d.pixels, d.width, 1, 6, .{ 230, 200, 60 }, 0);
    try expectColor(d.pixels, d.width, 6, 6, .{ 40, 200, 230 }, 0);
}

test "JPEG 解码尺寸正确、颜色在有损容差内" {
    const d = try decodeRGBA8(quad_jpg);
    defer d.deinit();
    try std.testing.expectEqual(@as(u32, 8), d.width);
    try std.testing.expectEqual(@as(u32, 8), d.height);
    // 8×8 的 JPEG 有损很严重，容差给 24；只验"四个象限确实各自不同"而不验精确值。
    try expectColor(d.pixels, d.width, 2, 2, .{ 230, 60, 60 }, 24);
    try expectColor(d.pixels, d.width, 5, 5, .{ 40, 200, 230 }, 24);
}

test "坏数据与空数据走错误返回，不崩" {
    try std.testing.expectError(error.EmptyData, decodeRGBA8(&.{}));
    try std.testing.expectError(error.DecodeFailed, decodeRGBA8("not an image"));
    // 截断的 PNG：头还在、数据不全
    try std.testing.expectError(error.DecodeFailed, decodeRGBA8(quad_png[0..20]));
}

test "decodeScaledRGBA8：等比缩到上限、四象限颜色不串" {
    // 8×8 的 quad.png 缩到 4×4：每个 2×2 块内同色，box 之后应精确等于原色
    const d = try decodeScaledRGBA8(quad_png, 4, 4);
    defer d.deinit();
    try std.testing.expectEqual(@as(u32, 4), d.width);
    try std.testing.expectEqual(@as(u32, 4), d.height);
    try std.testing.expectEqual(@as(usize, 4 * 4 * 4), d.pixels.len);
    try std.testing.expect(d.scaled);
    try expectColor(d.pixels, d.width, 0, 0, .{ 230, 60, 60 }, 0);
    try expectColor(d.pixels, d.width, 3, 0, .{ 40, 60, 230 }, 0);
    try std.testing.expectEqual(@as(u8, 255), d.pixels[3]);
}

test "decodeScaledRGBA8：只缩不放，够小就原样返回" {
    // 上限比原图大 → 不放大，尺寸原样、仍走 stb 释放路径
    const big = try decodeScaledRGBA8(quad_png, 800, 800);
    defer big.deinit();
    try std.testing.expectEqual(@as(u32, 8), big.width);
    try std.testing.expectEqual(@as(u32, 8), big.height);
    try std.testing.expect(!big.scaled);

    // max=0 视为"不缩放"
    const off = try decodeScaledRGBA8(quad_png, 0, 0);
    defer off.deinit();
    try std.testing.expectEqual(@as(u32, 8), off.width);

    // 非等比上限按更紧的那个方向缩：上限 6×3 → 3×3（不是 6×6）
    const tight = try decodeScaledRGBA8(quad_png, 6, 3);
    defer tight.deinit();
    try std.testing.expectEqual(@as(u32, 3), tight.width);
    try std.testing.expectEqual(@as(u32, 3), tight.height);

    // 上限 1×1 也不能缩成 0 宽
    const one = try decodeScaledRGBA8(quad_png, 1, 1);
    defer one.deinit();
    try std.testing.expectEqual(@as(u32, 1), one.width);
    try std.testing.expectEqual(@as(u32, 1), one.height);
}

test "decodeScaledRGBA8：半透明边按 alpha 加权，不渗黑边" {
    // 手搓 2×2：左两列是不透明红，右两列是全透明（RGB=0）
    // 直接平均 RGB 会得到 (115,0,0) 的脏暗红；按 alpha 加权应仍是纯红。
    var px: [2 * 2 * 4]u8 = .{
        255, 0, 0, 255, 0, 0, 0, 0,
        255, 0, 0, 255, 0, 0, 0, 0,
    };
    // 等比：上限 1×2 → 缩比 min(1/2, 2/2) = 0.5 → 1×1，四个源像素进同一个格子
    const d = try scaleRGBA8(&px, 2, 2, 1, 2);
    defer d.deinit();
    try std.testing.expectEqual(@as(u32, 1), d.width);
    try std.testing.expectEqual(@as(u32, 1), d.height);
    try expectColor(d.pixels, d.width, 0, 0, .{ 255, 0, 0 }, 1);
    // alpha 是算术平均：(255+0+255+0)/4 = 127
    try std.testing.expectEqual(@as(u8, 127), d.pixels[3]);
}

test "peekSize 只读头，字节数不合规就拒" {
    const s = try peekSize(quad_png);
    try std.testing.expectEqual(@as(u32, 8), s.width);
    try std.testing.expectEqual(@as(u32, 8), s.height);
    try std.testing.expectError(error.EmptyData, peekSize(&.{}));
}

test "fuzz：任意字节只许出图或报错，不许崩" {
    // 普通 `zig build test` 只登记这个用例、不喂变异数据（空 corpus）。
    // 上游 fuzz 通道在 0.17.1 还没打通：Windows 报 `--fuzz not yet implemented for windows`，
    // Linux 报 `corrupted coverage file: pcs_len was zero`（纯 Zig 模块同样复发）。
    // 所以它现在只起类型检查和空跑作用；真正抗畸形输入靠下面那组手写样本。
    try std.testing.fuzz({}, fuzzDecode, .{});
}

fn fuzzDecode(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [64 * 1024]u8 = undefined;
    const len = smith.sliceWithHash(&buf, 0);
    const bytes = buf[0..len];

    // 头部嗅探：成功就必须守住它自己声明的上限，失败是正常结局。
    if (peekSize(bytes)) |sz| {
        try std.testing.expect(sz.width > 0);
        try std.testing.expect(sz.height > 0);
        try std.testing.expect(sz.width <= max_side);
        try std.testing.expect(sz.height <= max_side);
    } else |_| {}

    // 完整解码：要么出图，要么返回 DecodeError。越界、panic 都算 bug。
    if (decodeRGBA8(bytes)) |d| {
        defer d.deinit();
        try std.testing.expect(d.width > 0);
        try std.testing.expect(d.height > 0);
        try std.testing.expect(d.width <= max_side);
        try std.testing.expect(d.height <= max_side);
        try std.testing.expectEqual(
            @as(usize, d.width) * @as(usize, d.height) * 4,
            d.pixels.len,
        );
    } else |_| {}
}

// ---- 畸形输入回归：SECURITY.md 承诺"绕过上限算 in scope"，下面几条是它的证据 ----
//
// 不是 fuzz：stb_image 已在 OSS-Fuzz 常驻多年，重复扫它收益低。
// 这里钉的是 zfly 自己那三层闸（输入长度 / 单边 / 总像素）的顺序和边界。
// decodeRGBA8 第一行就是 `try peekSize(bytes)`，所以下列错误一定在进 stb 解码前返回。

/// 拿一份完整合法的 quad.png，只改 IHDR 里的宽高两个字段（偏移 16..24）。
/// stbi_info 只读头、不校验 CRC，所以能读到伪造尺寸而不用造出完整数据。
const Png = struct {
    buf: [quad_png.len]u8,

    fn init(w: u32, h: u32) Png {
        var self: Png = undefined;
        @memcpy(&self.buf, quad_png[0..quad_png.len]);
        std.mem.writeInt(u32, self.buf[16..20], w, .big);
        std.mem.writeInt(u32, self.buf[20..24], h, .big);
        return self;
    }

    fn bytes(self: *const Png) []const u8 {
        return &self.buf;
    }
};

test "畸形 PNG：单边超 8192 在解码前就被 TooLarge 挡住" {
    // 9000×9000 真解要 324 MB；这条证明它根本走不到分配那一步。
    const p = Png.init(9000, 9000);
    try std.testing.expectError(error.TooLarge, decodeRGBA8(p.bytes()));
    try std.testing.expectError(error.TooLarge, peekSize(p.bytes()));
}

test "畸形 PNG：总像素超 24M 但单边合规，也要被挡住" {
    // 8000×4000 = 32M > 24M，单边 8000 < 8192：走的是第二条闸，不是第一条。
    const p = Png.init(8000, 4000);
    try std.testing.expectError(error.TooLarge, decodeRGBA8(p.bytes()));
}

test "畸形 PNG：宽高为 0 不许解出图" {
    // stb 自己的 info 就把 0 维拒了，所以实际走 DecodeFailed；
    // peekSize 里的 EmptyImage 是同一结局的保险分支，两条都算合格。
    const p = Png.init(0, 0);
    if (decodeRGBA8(p.bytes())) |d| {
        d.deinit();
        return error.TestUnexpectedResult;
    } else |e| {
        try std.testing.expect(e == error.EmptyImage or e == error.DecodeFailed);
    }
}

test "畸形 PNG：宽高 0xFFFFFFFF 不许把 c_int→u32 转崩" {
    // 0xFFFFFFFF 进 stb 的 c_int 是 -1；裸 @intCast 到 u32 在 Debug 会 panic。
    // 允许的唯一结局是干净报错。
    const p = Png.init(0xFFFFFFFF, 0xFFFFFFFF);
    if (decodeRGBA8(p.bytes())) |d| {
        d.deinit();
        return error.TestUnexpectedResult;
    } else |e| {
        try std.testing.expect(e == error.TooLarge or e == error.DecodeFailed);
    }
}

test "畸形 PNG：截断在 IHDR 中途返回 DecodeFailed" {
    try std.testing.expectError(error.DecodeFailed, decodeRGBA8(quad_png[0..20]));
}

test "畸形输入：超过 32 MB 在碰 stb 之前返回 InputTooLarge" {
    // 只验证"长度闸在最前面"：内容不读，所以不 memset。
    const a = std.heap.page_allocator;
    const n = max_input_bytes + 1;
    const buf = try a.alloc(u8, n);
    defer a.free(buf);
    try std.testing.expectError(error.InputTooLarge, decodeRGBA8(buf));
    try std.testing.expectError(error.InputTooLarge, peekSize(buf));
}
