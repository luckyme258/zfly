//! 纹理 atlas：程序化生成小图标 + shelf 打包（M1 的“纹理加载 + atlas 基础”）
//! 生成的像素是 RGBA8、直通 alpha；上传由 backend 负责（DEFAULT 用途 + UpdateSubresource）。

const std = @import("std");

pub const Region = struct {
    x: u32 = 0,
    y: u32 = 0,
    u0: f32,
    v0: f32,
    u1: f32,
    v1: f32,
    w: f32,
    h: f32,
};

pub const IconKind = enum { disc, stripes, ring, check };

/// 图集里的一块矩形（像素坐标）。分配、回收、上传都按它走
pub const Rect = struct {
    x: u32 = 0,
    y: u32 = 0,
    w: u32 = 0,
    h: u32 = 0,
};

pub const Sheet = struct {
    width: u32,
    height: u32,
    pixels: []u8,
    backing: std.mem.Allocator,
    cursor_x: u32 = 0,
    cursor_y: u32 = 0,
    shelf_h: u32 = 0,

    /// 回收来的空洞（#25）。字形是有寿命的：淘汰下来的区域先记在这里，
    /// 下次要同样大小的块时优先从这里捡，捡不着才往后开新 shelf。
    /// 里面不允许出现互相重叠或与 cursor 之后区域重叠的块。
    free_list: std.ArrayListUnmanaged(Rect) = .empty,
    /// 已用像素（诊断：占用率、碎片判断）
    used_px: u64 = 0,
    /// 从空洞里捡回来的分配次数（诊断：复用率高说明碎片还好）
    reused: u32 = 0,

    pub fn init(backing: std.mem.Allocator, width: u32, height: u32) !Sheet {
        const px = try backing.alloc(u8, @as(usize, width) * height * 4);
        @memset(px, 0);
        return .{ .width = width, .height = height, .pixels = px, .backing = backing };
    }

    pub fn deinit(self: *Sheet) void {
        self.free_list.deinit(self.backing);
        self.backing.free(self.pixels);
    }

    pub fn capacityPx(self: *const Sheet) u64 {
        return @as(u64, self.width) * self.height;
    }

    /// 统一分配入口：先 best-fit 捡空洞，再顺着 shelf 往后排。
    /// 放不下返回 null 且不改动已有分配 —— 调用方（text 层）会先淘汰冷块再重试。
    pub fn allocBlock(self: *Sheet, w: u32, h: u32) ?Rect {
        if (w == 0 or h == 0) return null;
        if (self.takeFree(w, h)) |r| return r;
        return self.advanceCursor(w, h);
    }

    /// 回收一块（#25）。像素不清零：新块写入时会整块盖掉，没盖到的部分没人引用。
    pub fn release(self: *Sheet, x: u32, y: u32, w: u32, h: u32) void {
        if (w == 0 or h == 0) return;
        if (x >= self.width or y >= self.height) return;
        const rw = @min(w, self.width - x);
        const rh = @min(h, self.height - y);
        self.used_px -|= @as(u64, rw) * rh;
        self.pushFree(.{ .x = x, .y = y, .w = rw, .h = rh });
    }

    fn takeFree(self: *Sheet, w: u32, h: u32) ?Rect {
        var best: ?usize = null;
        var best_area: u64 = std.math.maxInt(u64);
        for (self.free_list.items, 0..) |f, i| {
            if (f.w < w or f.h < h) continue;
            const area = @as(u64, f.w) * f.h;
            // 面积一样取靠上的：同一 shelf 上的块更容易和邻居再合并，碎片长得慢
            if (area < best_area or (area == best_area and best != null and f.y < self.free_list.items[best.?].y)) {
                best = i;
                best_area = area;
            }
        }
        const i = best orelse return null;
        const f = self.free_list.swapRemove(i);

        // 切出余量：右边一条（同高）+ 下面一整条。太窄的碎片不留（装不下任何字形，只会拖慢扫描）
        if (f.w - w >= 2) self.pushFree(.{ .x = f.x + w, .y = f.y, .w = f.w - w, .h = h });
        if (f.h - h >= 2) self.pushFree(.{ .x = f.x, .y = f.y + h, .w = f.w, .h = f.h - h });

        self.reused += 1;
        self.used_px += @as(u64, w) * h;
        return .{ .x = f.x, .y = f.y, .w = w, .h = h };
    }

    fn advanceCursor(self: *Sheet, w: u32, h: u32) ?Rect {
        const pad: u32 = 2;
        if (self.cursor_x + w + pad > self.width) {
            // 换行前把本排右边的尾巴记成空洞：一排排到最后常常只剩十几个像素，
            // 塞不下刚才那个字，但窄字形、小图标还能用上（#25）。不记就是永久浪费。
            if (self.cursor_x + 2 <= self.width and self.shelf_h > 2) {
                self.pushFree(.{ .x = self.cursor_x, .y = self.cursor_y, .w = self.width - self.cursor_x, .h = self.shelf_h });
            }
            self.cursor_x = 0;
            self.cursor_y += self.shelf_h + pad;
            self.shelf_h = 0;
        }
        if (self.cursor_y + h + pad > self.height) return null;
        const r = Rect{ .x = self.cursor_x, .y = self.cursor_y, .w = w, .h = h };
        self.cursor_x += w + pad;
        if (h > self.shelf_h) self.shelf_h = h;
        self.used_px += @as(u64, w) * h;
        return r;
    }

    /// 记一个空洞，并尽量与同排邻居合并（字形同高同排的情况最多，合并后是一条长条）。
    /// 只做左右合并：上下合并出来的块高度不一致，捡的时候多半还是装不下。
    fn pushFree(self: *Sheet, r0: Rect) void {
        var r = r0;
        if (r.w < 2 or r.h < 2) return;
        var merged = true;
        while (merged) {
            merged = false;
            var i: usize = 0;
            while (i < self.free_list.items.len) : (i += 1) {
                const f = self.free_list.items[i];
                if (f.y != r.y or f.h != r.h) continue;
                if (f.x + f.w == r.x) {
                    r.x = f.x;
                    r.w += f.w;
                } else if (r.x + r.w == f.x) {
                    r.w += f.w;
                } else continue;
                _ = self.free_list.swapRemove(i);
                merged = true;
                break;
            }
        }
        self.free_list.append(self.backing, r) catch {};
    }

    /// shelf 打包：一行一行往右排，排不下换行。留 2px 间隙防采样串色。
    pub fn addIcon(self: *Sheet, kind: IconKind, size: u32) !Region {
        const r = self.allocBlock(size, size) orelse return error.AtlasFull;
        paint(self.pixels, self.width, r.x, r.y, size, kind);
        return self.regionAt(r.x, r.y, size, size);
    }

    /// 往图集里贴一张 8 位 alpha 位图，染成 rgb 颜色。
    /// 字形就是走这条路：DirectWrite 出来的是灰度覆盖度，图集里存成白色 + alpha。
    pub fn addBitmap(self: *Sheet, w: u32, h: u32, alpha: []const u8, rgb: [3]f32) !Region {
        if (w == 0 or h == 0) return error.EmptyBitmap;
        const r = self.allocBlock(w, h) orelse return error.AtlasFull;
        self.blit(r, w, h, alpha, rgb);
        return self.regionAt(r.x, r.y, r.w, r.h);
    }

    /// 把 8 位 alpha 位图染成 rgb 贴进已分配好的块里（分配与填充分开，回收路径要复用）
    pub fn blit(self: *Sheet, r: Rect, w: u32, h: u32, alpha: []const u8, rgb: [3]f32) void {
        if (w == 0 or h == 0) return;
        const x = r.x;
        const y = r.y;
        const cr: u8 = @intFromFloat(@min(255.0, @max(0.0, rgb[0] * 255.0)));
        const cg: u8 = @intFromFloat(@min(255.0, @max(0.0, rgb[1] * 255.0)));
        const cb: u8 = @intFromFloat(@min(255.0, @max(0.0, rgb[2] * 255.0)));
        for (0..h) |yy| {
            const dst_row = (@as(usize, y + @as(u32, @intCast(yy))) * self.width + x) * 4;
            const src_row = yy * w;
            for (0..w) |xx| {
                const a = alpha[src_row + xx];
                const o = dst_row + xx * 4;
                self.pixels[o + 0] = cr;
                self.pixels[o + 1] = cg;
                self.pixels[o + 2] = cb;
                self.pixels[o + 3] = a;
            }
        }
    }

    /// 贴一张**三通道覆盖率**位图（ClearType 3x1）：源数据每像素 3 字节（R/G/B），
    /// 已由调用方过完 gamma + sRGB 编码（图集纹理是 R8G8B8A8_UNORM_SRGB，采样时硬件会反解码）。
    ///
    /// alpha 一律写 0，这是有意的"失败安全"：这张图只能走三通道混合（`Backend` 的 ct
    /// 混合态 + `ps_ct`）。万一它被当成普通白字（白 RGB + alpha）画出去，alpha=0 等于
    /// 什么都不画——只是缺字，一眼能看出来；alpha=255 会糊一整块白，把整页盖掉。
    pub fn blitRGB(self: *Sheet, r: Rect, w: u32, h: u32, rgb: []const u8) void {
        if (w == 0 or h == 0) return;
        const x = r.x;
        const y = r.y;
        for (0..h) |yy| {
            const dst_row = (@as(usize, y + @as(u32, @intCast(yy))) * self.width + x) * 4;
            const src_row = yy * w * 3;
            for (0..w) |xx| {
                const s = src_row + xx * 3;
                const o = dst_row + xx * 4;
                self.pixels[o + 0] = rgb[s + 0];
                self.pixels[o + 1] = rgb[s + 1];
                self.pixels[o + 2] = rgb[s + 2];
                self.pixels[o + 3] = 0;
            }
        }
    }

    /// 预烘一张「圆角矩形软影」：内部 alpha 满、外缘按 soft 像素平滑衰减。
    /// 用的时候拉成一个 quad 贴在面板后面（顶点色染黑），零额外 pass、零额外 RT
    pub fn addShadow(self: *Sheet, size: u32, soft: f32) !Region {
        const r = self.allocBlock(size, size) orelse return error.AtlasFull;
        paintShadow(self.pixels, self.width, r.x, r.y, size, soft);
        return self.regionAt(r.x, r.y, size, size);
    }

    pub fn regionAt(self: *Sheet, x: u32, y: u32, w: u32, h: u32) Region {
        const wf: f32 = @floatFromInt(self.width);
        const hf: f32 = @floatFromInt(self.height);
        const xf: f32 = @floatFromInt(x);
        const yf: f32 = @floatFromInt(y);
        const swf: f32 = @floatFromInt(w);
        const shf: f32 = @floatFromInt(h);
        return .{
            .x = x,
            .y = y,
            .u0 = xf / wf,
            .v0 = yf / hf,
            .u1 = (xf + swf) / wf,
            .v1 = (yf + shf) / hf,
            .w = swf,
            .h = shf,
        };
    }
};

const Color = [4]f32;

fn putPixel(px: []u8, sheet_w: u32, x: u32, y: u32, c: Color) void {
    const o = (@as(usize, y) * sheet_w + x) * 4;
    px[o + 0] = @intFromFloat(@min(255.0, @max(0.0, c[0] * 255.0)));
    px[o + 1] = @intFromFloat(@min(255.0, @max(0.0, c[1] * 255.0)));
    px[o + 2] = @intFromFloat(@min(255.0, @max(0.0, c[2] * 255.0)));
    px[o + 3] = @intFromFloat(@min(255.0, @max(0.0, c[3] * 255.0)));
}

fn sdRoundBox(px: f32, py: f32, bx: f32, by: f32, r: f32) f32 {
    const qx = @abs(px) - bx + r;
    const qy = @abs(py) - by + r;
    const mx = @max(qx, 0);
    const my = @max(qy, 0);
    const inner = @min(@max(qx, qy), 0);
    return inner + @sqrt(mx * mx + my * my) - r;
}

fn sdSegment(px: f32, py: f32, ax: f32, ay: f32, bx: f32, by: f32) f32 {
    const pax = px - ax;
    const pay = py - ay;
    const bax = bx - ax;
    const bay = by - ay;
    const h = @max(0, @min(1, (pax * bax + pay * bay) / (bax * bax + bay * bay)));
    const dx = pax - bax * h;
    const dy = pay - bay * h;
    return @sqrt(dx * dx + dy * dy);
}

fn paintShadow(pixels: []u8, sheet_w: u32, ox: u32, oy: u32, size: u32, soft: f32) void {
    const s: f32 = @floatFromInt(size);
    const half = s * 0.5;
    // 核心矩形比贴图小 soft：剩下的那一圈就是衰减区（角上也一样，所以角半径取 soft）
    const core = @max(1.0, half - soft - 1.0);

    var yy: u32 = 0;
    while (yy < size) : (yy += 1) {
        var xx: u32 = 0;
        while (xx < size) : (xx += 1) {
            const pxf: f32 = @floatFromInt(xx);
            const pyf: f32 = @floatFromInt(yy);
            const px = pxf + 0.5 - half;
            const py = pyf + 0.5 - half;
            const d = sdRoundBox(px, py, core, core, soft * 0.7);
            // 距离转为 0..1 的覆盖率：内部=1，soft 像素之外=0
            const t = @max(0.0, @min(1.0, -d / soft));
            const a = t * t * (3.0 - 2.0 * t);
            if (a > 0.004) putPixel(pixels, sheet_w, ox + xx, oy + yy, .{ 1, 1, 1, a });
        }
    }
}

fn paint(pixels: []u8, sheet_w: u32, ox: u32, oy: u32, size: u32, kind: IconKind) void {
    const s: f32 = @floatFromInt(size);
    const half = s * 0.5;
    const r = s * 0.5 - 2.0;

    var yy: u32 = 0;
    while (yy < size) : (yy += 1) {
        var xx: u32 = 0;
        while (xx < size) : (xx += 1) {
            const pxf: f32 = @floatFromInt(xx);
            const pyf: f32 = @floatFromInt(yy);
            const px = pxf + 0.5 - half;
            const py = pyf + 0.5 - half;

            var c: Color = .{ 0, 0, 0, 0 };
            switch (kind) {
                .disc => {
                    const d = @sqrt(px * px + py * py) - r;
                    const a = @max(0.0, @min(1.0, 0.5 - d));
                    const t = @max(0.0, @min(1.0, 1.0 - @sqrt(px * px + py * py) / r));
                    c = .{ 0.28 + 0.42 * t, 0.55 + 0.35 * t, 0.95, a };
                },
                .stripes => {
                    const box = sdRoundBox(px, py, half - 2.0, half - 2.0, s * 0.22);
                    const a = @max(0.0, @min(1.0, 0.5 - box));
                    const ph = @mod(pxf + pyf, 18.0);
                    const stripe = ph < 9.0;
                    c = if (stripe)
                        .{ 0.98, 0.60, 0.26, a }
                    else
                        .{ 0.86, 0.44, 0.14, a };
                },
                .ring => {
                    const d = @abs(@sqrt(px * px + py * py) - r * 0.72) - s * 0.09;
                    const a = @max(0.0, @min(1.0, 0.5 - d));
                    c = .{ 0.34, 0.85, 0.55, a };
                },
                .check => {
                    const box = sdRoundBox(px, py, half - 2.0, half - 2.0, s * 0.22);
                    const a_box = @max(0.0, @min(1.0, 0.5 - box));
                    const d1 = sdSegment(px, py, -r * 0.45, 0.02 * s, -r * 0.12, r * 0.32) - s * 0.06;
                    const d2 = sdSegment(px, py, -r * 0.12, r * 0.32, r * 0.42, -r * 0.30) - s * 0.06;
                    const glyph = @max(0.0, @min(1.0, 0.5 - @min(d1, d2)));
                    c = .{
                        0.62 + 0.3 * glyph,
                        0.46 + 0.42 * glyph,
                        0.95,
                        a_box,
                    };
                },
            }
            if (c[3] > 0.004) putPixel(pixels, sheet_w, ox + xx, oy + yy, c);
        }
    }
}
