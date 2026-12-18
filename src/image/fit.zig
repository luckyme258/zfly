//! 图片在目标框里怎么放。只算两样东西：交给 `scene.imageTex` 的 UV 矩形，
//! 和 `contain` 时节点该用的内缩尺寸。
//!
//! 为什么放在这里而不是渲染层：图元层早就收任意 UV（`imageTex(..., uv)`），
//! 裁切完全可以在 UV 上表达，GPU 侧一行不用改。真正缺的是「按图片原始宽高比
//! 算裁切窗口」这一步，以前没人算，全 UV `{0,0,1,1}` 就把横图硬撑进竖框，
//! 真人脸都被拉宽（15.7 真实数据实测）。

pub const Mode = enum {
    /// 撑满框，不看长宽比（老行为，会变形）
    stretch,
    /// 比例优先、框填满：多出来的部分从 UV 上裁掉（居中）
    cover,
    /// 完整看图：等比缩到框里，四边留空（节点尺寸比框小，由布局居中）
    contain,
};

pub const Placement = struct {
    /// 0..1 贴图坐标，交给 `imageTex`
    uv: [4]f32 = .{ 0, 0, 1, 1 },
    /// 节点应该用的宽高：`stretch` / `cover` 与目标框相同，`contain` 等比内缩
    w: f32,
    h: f32,
};

/// `box_w/h` 是目标框（已乘缩放），`img_w/h` 是纹理真实像素尺寸。
pub fn place(mode: Mode, box_w: f32, box_h: f32, img_w: u32, img_h: u32) Placement {
    const full = Placement{ .uv = .{ 0, 0, 1, 1 }, .w = box_w, .h = box_h };
    // 缺尺寸就没法算比例：退回撑满，至少不会除零
    if (box_w <= 0 or box_h <= 0 or img_w == 0 or img_h == 0) return full;

    const src: f32 = @as(f32, @floatFromInt(img_w)) / @as(f32, @floatFromInt(img_h));
    const dst: f32 = box_w / box_h;

    switch (mode) {
        .stretch => return full,
        .cover => {
            // 图比框宽 → 高度已经够、左右溢出，横向裁；反之纵向裁
            if (src > dst) {
                const uw = dst / src;
                const x0 = (1 - uw) * 0.5;
                return .{ .uv = .{ x0, 0, x0 + uw, 1 }, .w = box_w, .h = box_h };
            }
            const vh = src / dst;
            const y0 = (1 - vh) * 0.5;
            return .{ .uv = .{ 0, y0, 1, y0 + vh }, .w = box_w, .h = box_h };
        },
        .contain => {
            // 图比框宽 → 宽度贴满，上下留边；反之高度贴满，左右留边
            if (src > dst) return .{ .uv = .{ 0, 0, 1, 1 }, .w = box_w, .h = box_w / src };
            return .{ .uv = .{ 0, 0, 1, 1 }, .w = box_h * src, .h = box_h };
        },
    }
}

const testing = @import("std").testing;

test "cover：16:9 横图进 3:4 竖框，横向裁到中间 42%" {
    // dst=0.75, src=1.7778 -> uw = 0.4218
    const p = place(.cover, 300, 400, 1920, 1080);
    try testing.expectEqual(@as(f32, 300), p.w);
    try testing.expectEqual(@as(f32, 400), p.h);
    const uw = p.uv[2] - p.uv[0];
    try testing.expect(@abs(uw - 0.421875) < 0.001);
    try testing.expect(@abs(p.uv[0] - (1 - uw) * 0.5) < 0.001);
    try testing.expectEqual(@as(f32, 0), p.uv[1]);
    try testing.expectEqual(@as(f32, 1), p.uv[3]);
}

test "cover：竖图进横框，纵向裁" {
    const p = place(.cover, 400, 300, 1080, 1920);
    try testing.expect(@abs((p.uv[3] - p.uv[1]) - 0.421875) < 0.001);
    try testing.expectEqual(@as(f32, 0), p.uv[0]);
}

test "cover：同比例图不裁" {
    const p = place(.cover, 300, 400, 900, 1200);
    try testing.expectEqual([4]f32{ 0, 0, 1, 1 }, p.uv);
    try testing.expectEqual(@as(f32, 300), p.w);
    try testing.expectEqual(@as(f32, 400), p.h);
}

test "contain：横图进竖框，宽度贴满、高度内缩" {
    const p = place(.contain, 300, 400, 1920, 1080);
    try testing.expectEqual(@as(f32, 300), p.w);
    try testing.expect(@abs(p.h - 168.75) < 0.01);
    try testing.expectEqual([4]f32{ 0, 0, 1, 1 }, p.uv);
}

test "contain：竖图进横框，高度贴满、宽度内缩" {
    const p = place(.contain, 400, 300, 1080, 1920);
    try testing.expectEqual(@as(f32, 300), p.h);
    try testing.expect(@abs(p.w - 168.75) < 0.01);
}

test "stretch：永远撑满、不动 UV" {
    const p = place(.stretch, 300, 400, 1920, 1080);
    try testing.expectEqual([4]f32{ 0, 0, 1, 1 }, p.uv);
    try testing.expectEqual(@as(f32, 300), p.w);
    try testing.expectEqual(@as(f32, 400), p.h);
}

test "尺寸缺一就退回撑满，不除零" {
    const p = place(.cover, 300, 400, 0, 0);
    try testing.expectEqual([4]f32{ 0, 0, 1, 1 }, p.uv);
    const q = place(.contain, 0, 0, 1920, 1080);
    try testing.expectEqual(@as(f32, 0), q.w);
}
